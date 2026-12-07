# Fixed desktop-audio helper on one long-lived channel: captures the monitor of
# the default sink (desktop speakers keep playing), Opus-encodes 10 ms frames
# through libopus via ctypes and writes a self-describing stream to stdout.
# Stream: one ASCII header line, then records [type u8][length u16 LE][payload]:
#  type 1 audio:  [sequence u32 LE][flags u8][Opus packet]; flags bit 0 = first
#                 packet, bit 1 = packets before this one were dropped or not
#                 captured. The sequence counts 10 ms of desktop time, so gaps show.
#  type 2 status: [code u8] 1 streaming, 2 no pw-record, 3 no stdbuf, 4 no libopus,
#                 5 capture failed, 6 encoder failed. Codes 2..6 end the helper.
# Stdout is non-blocking behind a small queue: when the reader falls behind, the
# oldest whole audio records are dropped while capture and encoding go on, so a
# stalled network never builds a backlog here. Nothing written for GIVE_UP
# seconds, stdin EOF, SIGTERM or SIGHUP end the helper; the capture child dies
# with it (PR_SET_PDEATHSIG). A capture that stops delivering is restarted.
# Standard library only.
# No backslashes: the remote login shell may be fish, which interprets them.
import os,sys,struct,ctypes,signal,shutil,subprocess,select,time,fcntl,termios,stat,collections
HEADER=b'SIGIL-AUDIO 1 opus 48000 2 480'+bytes([10])
RATE=48000; CHANNELS=2; FRAME=480; FRAME_BYTES=FRAME*CHANNELS*2; FRAME_SECONDS=0.01; MAX_PACKET=1275
STREAMING=1; NO_PW_RECORD=2; NO_STDBUF=3; NO_OPUS=4; CAPTURE_FAILED=5; ENCODER_FAILED=6
FIRST=1; GAP=2
RECORD=struct.Struct('<BH'); AUDIO=struct.Struct('<IB')
# A new capture must deliver within FIRST_DATA; one that then goes quiet for
# STALL seconds is restarted, at most RESTARTS times per RESTART_WINDOW.
FIRST_DATA=4.0; STALL=1.5; RESTARTS=3; RESTART_WINDOW=60.0
# At most QUEUE audio records (100 ms) wait for stdout. Output the reader has
# left unread for HOLD seconds stops further writes, so what sits in the pipe
# stays young; GIVE_UP seconds without writing anything means the client is gone
# (longer than the freezes Wi-Fi loss can put on the whole connection).
QUEUE=10; HOLD=0.1; GIVE_UP=30.0
def stop(*_): raise SystemExit(0)
class Out:
 def __init__(self):
  self.queue=collections.deque(); self.head=HEADER; self.first=True
  self.stuck=None; self.unread_since=None; self.dropped=0
  os.set_blocking(1,False)
  # One page: the reader must drain it before select reports stdout writable.
  try: fcntl.fcntl(1,fcntl.F_SETPIPE_SZ,4096)
  except (OSError,AttributeError): pass
  try:
   mode=os.fstat(1).st_mode
   self.probe=termios.FIONREAD if stat.S_ISFIFO(mode) else termios.TIOCOUTQ if stat.S_ISSOCK(mode) else None
  except (OSError,AttributeError): self.probe=None
 def pending(self): return bool(self.head or self.queue)
 def unread(self):
  # Bytes written but not yet read by the other side, when the kernel says.
  if self.probe is None: return 0
  try: return struct.unpack('i',fcntl.ioctl(1,self.probe,bytes(4)))[0]
  except OSError: return 0
 def held(self,now):
  if self.head: return False
  if self.unread()<=0: self.unread_since=None; return False
  if self.unread_since is None: self.unread_since=now
  return now-self.unread_since>HOLD
 def audio(self,sequence,packet,gap):
  self.queue.append((sequence,packet,gap))
  audio=[item for item in self.queue if item[0] is not None]
  if len(audio)>QUEUE:
   # The oldest whole record goes; the one after it carries the gap.
   self.queue.remove(audio[0]); self.dropped+=1
   at=self.queue.index(audio[1]); self.queue[at]=audio[1][:2]+(True,)
 def status(self,code): self.queue.append((None,code,False))
 def encode(self,item):
  sequence,body,gap=item
  if sequence is None: return RECORD.pack(2,1)+bytes([body])
  flags=FIRST if self.first else GAP if gap else 0
  return RECORD.pack(1,AUDIO.size+len(body))+AUDIO.pack(sequence&0xffffffff,flags)+body
 def flush(self):
  # Whole records only: a started record is always finished first, and a
  # record is taken off the queue only once its first bytes are out.
  while self.pending():
   item=None if self.head else self.queue[0]
   data=self.head if item is None else self.encode(item)
   try: written=os.write(1,data)
   except BlockingIOError: return
   self.stuck=None
   if item is not None:
    self.queue.popleft()
    if item[0] is not None: self.first=False
   self.head=data[written:]
 def tick(self,now):
  if not self.pending(): self.stuck=None
  elif self.stuck is None: self.stuck=now
  return self.stuck is not None and now-self.stuck>GIVE_UP
 def finish(self,code):
  # A terminal status replaces queued audio and gets a short chance to go out.
  self.queue=collections.deque(item for item in self.queue if item[0] is None); self.status(code)
  deadline=time.monotonic()+2
  while self.pending() and time.monotonic()<deadline:
   self.flush()
   if self.pending(): select.select([],[1],[],max(0.0,deadline-time.monotonic()))
def encoder():
 lib=None
 for name in ('libopus.so.0','libopus.so'):
  try: lib=ctypes.CDLL(name); break
  except OSError: pass
 if lib is None: return None
 lib.opus_encoder_create.restype=ctypes.c_void_p
 lib.opus_encoder_create.argtypes=[ctypes.c_int32,ctypes.c_int,ctypes.c_int,ctypes.POINTER(ctypes.c_int)]
 lib.opus_encode.restype=ctypes.c_int32
 lib.opus_encode.argtypes=[ctypes.c_void_p,ctypes.c_char_p,ctypes.c_int,ctypes.c_char_p,ctypes.c_int32]
 lib.opus_encoder_ctl.restype=ctypes.c_int
 error=ctypes.c_int(0)
 # OPUS_APPLICATION_RESTRICTED_LOWDELAY: CELT only, 2.5 ms lookahead.
 state=lib.opus_encoder_create(RATE,CHANNELS,2051,ctypes.byref(error))
 if not state or error.value: return None
 # OPUS_SET_BITRATE 128 kbit/s; VBR is the default, so digital silence costs 3 bytes.
 if lib.opus_encoder_ctl(ctypes.c_void_p(state),ctypes.c_int(4002),ctypes.c_int32(128000)): return None
 out=ctypes.create_string_buffer(MAX_PACKET)
 def encode(pcm):
  size=lib.opus_encode(state,pcm,FRAME,out,MAX_PACKET)
  if size<1 or size>MAX_PACKET: raise RuntimeError('encode')
  return out.raw[:size]
 return encode
def bind_to_parent(parent):
 # Runs in the child before exec: SIGKILL when the helper dies, however it dies.
 try: ctypes.CDLL(None,use_errno=True).prctl(1,signal.SIGKILL,0,0,0)
 except (OSError,AttributeError): pass
 if os.getppid()!=parent: os._exit(1)
# --latency 512: PipeWire rounds to a power of two; 480 would force the whole graph to 256.
# stdbuf -o0 stops pw-record holding 4 KiB stdio blocks. No target: follows the default sink.
COMMAND=['stdbuf','-o0','pw-record','--raw','--format','s16','--rate',str(RATE),'--channels',str(CHANNELS),
 '--latency','512','-P','{ stream.capture.sink=true application.name=Sigil media.name=Sigil-desktop-audio }','-']
def spawn(parent):
 try: return subprocess.Popen(COMMAND,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,preexec_fn=lambda: bind_to_parent(parent))
 except OSError: return None
def end(child):
 if child is None: return
 if child.poll() is None: child.kill()
 try: child.wait(timeout=1)
 except subprocess.TimeoutExpired: pass
 child.stdout.close()
def main():
 for number in (signal.SIGTERM,signal.SIGHUP): signal.signal(number,stop)
 os.environ.setdefault('XDG_RUNTIME_DIR','/run/user/'+str(os.getuid()))
 out=Out()
 if not shutil.which('pw-record'): out.finish(NO_PW_RECORD); return 3
 if not shutil.which('stdbuf'): out.finish(NO_STDBUF); return 3
 encode=encoder()
 if encode is None: out.finish(NO_OPUS); return 3
 parent=os.getpid(); child=spawn(parent)
 if child is None: out.finish(CAPTURE_FAILED); return 1
 pending=bytearray(); sequence=0; streaming=False; delivered=False; dead=False
 started=time.monotonic(); last_data=started; last_frame=started; resumed=False; restarts=collections.deque()
 try:
  while True:
   now=time.monotonic()
   if out.tick(now): return 1
   deadline=last_data+STALL if delivered else started+FIRST_DATA
   if dead or now>=deadline:
    while restarts and now-restarts[0]>RESTART_WINDOW: restarts.popleft()
    # A first capture that never delivers is not retried: PipeWire is not answering.
    if not streaming or len(restarts)>=RESTARTS: out.finish(CAPTURE_FAILED); return 1
    restarts.append(now); end(child); child=spawn(parent)
    if child is None: out.finish(CAPTURE_FAILED); return 1
    pending=bytearray(); delivered=False; dead=False; started=now; resumed=True
    continue
   held=out.pending() and out.held(now)
   wait=deadline-now
   if held: wait=min(wait,0.01)
   if out.stuck is not None: wait=min(wait,out.stuck+GIVE_UP-now)
   capture=child.stdout.fileno()
   ready,writable,_=select.select([0,capture],[1] if out.pending() and not held else [],[],max(0.0,wait))
   if 0 in ready and not os.read(0,4096): return 0
   if writable: out.flush()
   if capture not in ready: continue
   chunk=os.read(capture,65536)
   if not chunk: dead=True; continue
   delivered=True; last_data=time.monotonic(); pending+=chunk
   while len(pending)>=FRAME_BYTES:
    frame=bytes(pending[:FRAME_BYTES]); del pending[:FRAME_BYTES]
    try: packet=encode(frame)
    except RuntimeError: out.finish(ENCODER_FAILED); return 1
    if resumed:
     # Desktop time a restarted capture missed still counts, so the client
     # sees the gap and can judge how old later packets are.
     sequence+=max(0,int((last_data-last_frame)/FRAME_SECONDS)-1)
    last_frame=last_data
    if not streaming: out.status(STREAMING); streaming=True
    out.audio(sequence,packet,resumed); sequence+=1; resumed=False
   if not out.held(last_data): out.flush()
 except OSError: return 1
 finally: end(child)
sys.exit(main())
