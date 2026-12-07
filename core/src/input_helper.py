# Fixed controller and relative-pointer helper on one long-lived channel.
# Reads strict binary packets from stdin and drives Linux uinput devices with
# the standard library only. Devices are created lazily and destroyed on EOF.
# The phone resends held pad state about every 0.5 s; after WATCHDOG seconds
# without any packet a lost link must not leave a pad held, so every pad goes
# neutral (devices stay) until packets resume and restore the real state.
# No backslashes: the remote login shell may be fish, which interprets them.
import os,sys,struct,fcntl,signal,time,select
UI_DEV_CREATE=0x5501; UI_DEV_DESTROY=0x5502; UI_DEV_SETUP=0x405c5503; UI_ABS_SETUP=0x401c5504
UI_SET_EVBIT=0x40045564; UI_SET_KEYBIT=0x40045565; UI_SET_RELBIT=0x40045566; UI_SET_ABSBIT=0x40045567
EV_SYN=0; EV_KEY=1; EV_REL=2; EV_ABS=3
EVENT=struct.Struct('@llHHi')
NEWLINE=bytes([10])
# Packet bits 0..10 in order: A B X Y LB RB Back Start Guide LeftStick RightStick
# (xpad layout: BTN_SOUTH, BTN_EAST, BTN_NORTH, BTN_WEST, ...). Bits 11..14 are the d-pad hat.
BUTTONS=(0x130,0x131,0x133,0x134,0x136,0x137,0x13a,0x13b,0x13c,0x13d,0x13e)
# code, min, max, fuzz, flat: ABS_X ABS_Y ABS_RX ABS_RY ABS_Z ABS_RZ ABS_HAT0X ABS_HAT0Y
STICK=(-32768,32767,16,128); TRIGGER=(0,255,0,0); HAT=(-1,1,0,0)
AXES=((0,)+STICK,(1,)+STICK,(3,)+STICK,(4,)+STICK,(2,)+TRIGGER,(5,)+TRIGGER,(16,)+HAT,(17,)+HAT)
PAD=struct.Struct('<BBIhhhhBB'); MOTION=struct.Struct('<Bhh')
SIZES={1:PAD.size,2:2,3:MOTION.size,4:1}
WATCHDOG=1.5
def status(word):
 try: os.write(1,word.encode()+NEWLINE)
 except OSError: pass
class Device:
 def __init__(self,name,bus,vendor,product,version,keys=(),rels=(),axes=()):
  self.fd=os.open('/dev/uinput',os.O_WRONLY|os.O_NONBLOCK|os.O_CLOEXEC)
  try:
   for kind,codes,request in ((EV_KEY,keys,UI_SET_KEYBIT),(EV_REL,rels,UI_SET_RELBIT),(EV_ABS,[a[0] for a in axes],UI_SET_ABSBIT)):
    if codes: fcntl.ioctl(self.fd,UI_SET_EVBIT,kind)
    for code in codes: fcntl.ioctl(self.fd,request,code)
   for code,low,high,fuzz,flat in axes:
    fcntl.ioctl(self.fd,UI_ABS_SETUP,struct.pack('=H2xiiiiii',code,0,low,high,fuzz,flat,0))
   fcntl.ioctl(self.fd,UI_DEV_SETUP,struct.pack('=HHHH80sI',bus,vendor,product,version,name.encode(),0))
   fcntl.ioctl(self.fd,UI_DEV_CREATE)
  except BaseException:
   os.close(self.fd); raise
 def emit(self,events):
  if events: os.write(self.fd,b''.join(EVENT.pack(0,0,t,c,v) for t,c,v in events+[(EV_SYN,0,0)]))
 def close(self):
  try: fcntl.ioctl(self.fd,UI_DEV_DESTROY)
  except OSError: pass
  os.close(self.fd)
class Pad:
 def __init__(self):
  # Xbox 360 wired identity, so SDL, Steam and Proton use their standard mapping.
  self.device=Device('Sigil Virtual Gamepad',0x03,0x045e,0x028e,0x0110,keys=BUTTONS,axes=AXES)
  self.buttons=0; self.axes=[0]*8
 def update(self,buttons,lx,ly,rx,ry,lt,rt):
  events=[(EV_KEY,code,(buttons>>bit)&1) for bit,code in enumerate(BUTTONS) if (buttons^self.buttons)>>bit&1]
  bit=lambda n:(buttons>>n)&1
  axes=[lx,ly,rx,ry,lt,rt,bit(14)-bit(13),bit(12)-bit(11)]
  events+=[(EV_ABS,AXES[i][0],v) for i,v in enumerate(axes) if v!=self.axes[i]]
  self.device.emit(events); self.buttons=buttons; self.axes=axes
 def held(self): return bool(self.buttons or any(self.axes))
 def release(self):
  # All buttons up and sticks centred before the device disappears.
  self.update(0,0,0,0,0,0,0)
def remove(pads):
 # evdev readers get ENODEV, not buffered events, once a device is destroyed;
 # give them a moment to consume the release first.
 for pad in pads:
  try: pad.release()
  except OSError: pass
 if pads: time.sleep(0.05)
 for pad in pads:
  try: pad.device.close()
  except OSError: pass
def stop(*_): raise SystemExit(0)
def main():
 for number in (signal.SIGTERM,signal.SIGHUP): signal.signal(number,stop)
 try: os.close(os.open('/dev/uinput',os.O_WRONLY|os.O_CLOEXEC))
 except OSError:
  status('nouinput'); return 3
 status('ready')
 pads={}; mouse=None; pending=b''; heard=time.monotonic()
 try:
  while True:
   held=[pad for pad in pads.values() if pad.held()]
   if held and not select.select([0],[],[],max(0,heard+WATCHDOG-time.monotonic()))[0]:
    for pad in held: pad.release()
    continue
   chunk=os.read(0,4096)
   if not chunk: return 0
   heard=time.monotonic()
   pending+=chunk
   while pending:
    size=SIZES.get(pending[0])
    if size is None: raise ValueError('unknown packet')
    if len(pending)<size: break
    packet=pending[:size]; pending=pending[size:]
    if packet[0]==1:
     _,index,buttons,lx,ly,rx,ry,lt,rt=PAD.unpack(packet)
     if index>3 or buttons>>15: raise ValueError('invalid pad state')
     if index not in pads: pads[index]=Pad()
     pads[index].update(buttons,lx,ly,rx,ry,lt,rt)
    elif packet[0]==2:
     if packet[1]>3: raise ValueError('invalid pad')
     if packet[1] in pads: remove([pads.pop(packet[1])])
    elif packet[0]==4:
     for pad in pads.values(): pad.release()
    else:
     _,dx,dy=MOTION.unpack(packet)
     if dx or dy:
      if mouse is None:
       # Button capabilities only make udev/libinput classify this as a mouse;
       # buttons and wheel still travel over Gliff.
       mouse=Device('Sigil Virtual Mouse',0x06,0,0,1,keys=(0x110,0x111,0x112),rels=(0,1))
      mouse.emit([(EV_REL,c,v) for c,v in ((0,dx),(1,dy)) if v])
 except (ValueError,OSError):
  status('failed'); return 1
 finally:
  remove(list(pads.values()))
  if mouse is not None:
   try: mouse.close()
   except OSError: pass
sys.exit(main())
