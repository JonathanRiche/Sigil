# Fixed authenticated desktop integration. No client shell fragments.
import sys,json,subprocess,os,glob,shutil,re
LIMIT=262144
def run(args):
 p=subprocess.Popen(['timeout','4',*args],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
 try:
  data=p.stdout.read(LIMIT+1)
  if len(data)>LIMIT: raise RuntimeError('host metadata too large')
  if p.wait(timeout=3): raise RuntimeError('host command failed')
  return data
 finally:
  if p.poll() is None: p.kill()
  p.stdout.close()
def query(name): return json.loads(run(['hyprctl','-j',name]))
def short(v,n=256): return str(v)[:n]
# SSH login channels may lack the compositor environment. Resolve only this
# user's unique live instance; never guess between multiple desktops.
os.environ.setdefault('XDG_RUNTIME_DIR','/run/user/'+str(os.getuid()))
os.environ.setdefault('OMARCHY_PATH','/usr/share/omarchy')
instances=json.loads(run(['hyprctl','instances','-j']))
instances=[i for i in instances if os.stat('/proc/'+str(i['pid'])).st_uid==os.getuid()]
selected=[i for i in instances if i['instance']==os.environ.get('HYPRLAND_INSTANCE_SIGNATURE')]
if not selected and len(instances)==1: selected=instances
if len(selected)!=1: raise RuntimeError('ambiguous or missing compositor session')
os.environ['HYPRLAND_INSTANCE_SIGNATURE']=selected[0]['instance']
os.environ['WAYLAND_DISPLAY']=selected[0]['wl_socket']
def focus(field,value):
 # Hyprland 0.56+ takes Lua dispatch calls and rejects the legacy form with a
 # nonzero status; older releases only know the legacy form. Values are
 # validated literals (hex address, decimal id or fixed e-1/e+1), never free text.
 try: run(['hyprctl','dispatch',{'window':'focuswindow','workspace':'workspace'}[field],value])
 except RuntimeError: run(['hyprctl','dispatch','hl.dsp.focus({ %s = "%s" })'%(field,value)])
LUA=[False]
def dispatch(legacy,lua):
 # The same legacy-then-Lua fallback as focus(); once Lua is known to be needed, it goes first.
 if not LUA[0]:
  try: return run(['hyprctl','dispatch',*legacy])
  except RuntimeError: LUA[0]=True
 run(['hyprctl','dispatch',lua])
NAME=re.compile('[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}')
GLIFF=re.compile('gliff-[0-9]{1,10}')
def gliff_screen(name):
 # Only a headless output gliff-server created; it must still exist.
 if not GLIFF.fullmatch(name): raise RuntimeError('not a Gliff screen')
 monitors=[m for m in query('monitors') if not m.get('disabled')]
 found=[m for m in monitors if m['name']==name]
 if not found: raise RuntimeError('phone-sized screen no longer exists')
 return found[0],monitors
def move_workspace(ws,monitor):
 if not NAME.fullmatch(monitor): raise RuntimeError('unexpected monitor name')
 dispatch(['moveworkspacetomonitor',str(ws),monitor],'hl.dsp.workspace.move({ workspace = "%d", monitor = "%s" })'%(ws,monitor))
def data_dirs(): return [os.path.expanduser('~/.local/share')]+[d for d in os.environ.get('XDG_DATA_DIRS','/usr/local/share:/usr/share').split(':') if d][:16]+['/var/lib/flatpak/exports/share',os.path.expanduser('~/.local/share/flatpak/exports/share')]
kind=int(sys.argv[1]); identity=sys.argv[2] if len(sys.argv)>2 else ''
if kind==1:
 clients=query('clients'); outputs=query('monitors'); workspaces=query('workspaces')
 if len(clients)>128 or len(outputs)>32 or len(workspaces)>128: raise RuntimeError('too many desktop items')
 battery=None
 for path in glob.glob('/sys/class/power_supply/*')[:64]:
  try:
   def read(name):
    with open(os.path.join(path,name)) as f: return f.read(128).strip()
   if read('type')=='Battery' and (not os.path.exists(os.path.join(path,'scope')) or read('scope')!='Device'):
    battery={'percent':max(0,min(100,int(read('capacity')))),'status':short(read('status'),32)}; break
  except (OSError,ValueError): pass
 # The active Omarchy theme, so a client can match the desktop. Top-level colour keys only.
 theme=None
 try:
  base=os.path.expanduser('~/.local/state/omarchy/current'); colors={}
  with open(os.path.join(base,'theme','colors.toml'),errors='replace') as f:
   for line in f.read(65536).splitlines():
    line=line.strip()
    if line.startswith('['): break
    m=re.fullmatch('([a-z_]{1,32}) *= *"(#[0-9A-Fa-f]{6}|dark|light)" *(#.*)?',line)
    if m and len(colors)<64: colors[m.group(1)]=m.group(2)
  label=''
  try:
   with open(os.path.join(base,'theme.name'),errors='replace') as f: label=short(f.read(128).strip(),64)
  except OSError: pass
  if 'background' in colors and 'foreground' in colors: theme={'name':label,'colors':colors}
 except OSError: pass
 result={'clients':[{'address':short(c['address'],32),'class':short(c.get('class',''),128),'title':short(c.get('title',''),256),'workspace':int(c['workspace']['id']),'monitor':int(c['monitor'])} for c in clients if c.get('mapped') and not c.get('hidden')],
 'outputs':[{'name':short(m['name'],128),'width':int(m['width']),'height':int(m['height']),'scale':float(m['scale']),'focused':bool(m.get('focused'))} for m in outputs if not m.get('disabled')],
 'workspaces':[{'id':int(w['id']),'name':short(w['name'],128),'monitor':short(w['monitor'],128)} for w in workspaces], 'battery':battery,'theme':theme,
 'capabilities':{'overview':False,'launcher':bool(shutil.which('omarchy-menu')),'volume':bool(shutil.which('omarchy-audio-output-volume')),'brightness':bool(shutil.which('omarchy-brightness-display')),'media':bool(shutil.which('omarchy-shell')),'text':bool(shutil.which('wtype'))}}
 encoded=json.dumps(result,separators=(',',':')).encode()
 if len(encoded)>65536: raise RuntimeError('projected metadata too large')
 sys.stdout.buffer.write(encoded)
elif kind==2:
 if identity not in [c['address'] for c in query('clients') if c.get('mapped')]: raise RuntimeError('window no longer exists')
 focus('window','address:'+identity)
elif kind in (3,4): focus('workspace','e-1' if kind==3 else 'e+1')
elif kind==5:
 if int(identity) not in [w['id'] for w in query('workspaces')]: raise RuntimeError('workspace no longer exists')
 if int(identity)<1: raise RuntimeError('special workspace selection unsupported')
 focus('workspace',identity)
elif kind in (6,7,8): run(['omarchy-audio-output-volume',{6:'raise',7:'lower',8:'mute-toggle'}[kind]])
elif kind in (9,10,11): run(['omarchy-shell','media',{9:'playPause',10:'next',11:'previous'}[kind]])
elif kind in (12,13): run(['omarchy-brightness-display','+5%' if kind==12 else '5%-'])
elif kind==14: run(['omarchy-menu','toggle'])
elif kind==15:
 text=sys.stdin.buffer.read(16385)
 if len(text)>16384 or b'\0' in text: raise RuntimeError('invalid text input')
 subprocess.run(['wtype','-'],input=text,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=5,check=True)
elif kind==16:
 # Display name and icon for one window class: one length byte, the UTF-8
 # name from the matching desktop entry (may be empty), then a small PNG (may be empty). Reads only this host's own
 # desktop entries and icon themes; the class is a validated literal.
 want=identity.lower(); best=None
 dirs=data_dirs()
 for d in dirs:
  for path in glob.glob(os.path.join(d,'applications','*.desktop'))[:4096]:
   base=os.path.basename(path)[:-8].lower(); name=None; wm=None; title=None
   try:
    with open(path,errors='replace') as f:
     for line in f.read(65536).splitlines():
      if line.startswith('Icon=') and name is None: name=line[5:].strip()
      elif line.startswith('StartupWMClass=') and wm is None: wm=line[15:].strip().lower()
      elif line.startswith('Name=') and title is None: title=line[5:].strip()
   except OSError: continue
   score=3 if wm==want else 2 if base==want else 1 if base.split('.')[-1] in (want.split('.')[-1],want.removeprefix('steam_app_')) else 0
   if score and (name or title) and (best is None or score>best[0]): best=(score,name,title)
 name=(best[1] if best else None) or identity
 label=''.join(c for c in ((best[2] if best else None) or '') if c.isprintable()).encode()[:64].decode(errors='ignore').encode()
 found=None
 if os.path.isabs(name):
  if os.path.isfile(name): found=name
 elif '/' not in name:
  for d in dirs:
   for sub in ('icons/hicolor/128x128/apps','icons/hicolor/96x96/apps','icons/hicolor/64x64/apps','icons/hicolor/256x256/apps','icons/hicolor/48x48/apps','icons/hicolor/scalable/apps','pixmaps'):
    for ext in ('.png','.svg'):
     candidate=os.path.join(d,sub,name+ext)
     if found is None and os.path.isfile(candidate): found=candidate
 data=b''
 if found and shutil.which('magick'):
  try: data=run(['magick','-background','none',found,'-resize','96x96','png:-'])
  except RuntimeError: data=b''
 elif found and found.endswith('.png') and os.path.getsize(found)<=60000:
  with open(found,'rb') as f: data=f.read(60001)
 if len(data)>60000: data=b''
 if not data and not label: raise RuntimeError('no desktop entry or icon')
 sys.stdout.buffer.write(bytes([len(label)])+label+data)
elif kind==17:
 # Launchable applications from this host's desktop entries, as [id,name] pairs.
 apps={}
 for d in data_dirs():
  for path in sorted(glob.glob(os.path.join(d,'applications','*.desktop')))[:4096]:
   ident=os.path.basename(path)[:-8]
   if ident in apps or not re.fullmatch('[A-Za-z0-9][A-Za-z0-9._-]{0,127}',ident): continue
   title=None; shown=True; application=False; runnable=False; main=False
   try:
    with open(path,errors='replace') as f:
     for line in f.read(65536).splitlines():
      if line.startswith('['): main=line.strip()=='[Desktop Entry]'; continue
      if not main: continue
      if line.startswith('Name=') and title is None: title=line[5:].strip()
      elif line.startswith('NoDisplay=') or line.startswith('Hidden='): shown=shown and line.split('=',1)[1].strip().lower()!='true'
      elif line.startswith('Type='): application=line[5:].strip()=='Application'
      elif line.startswith('Exec='): runnable=True
   except OSError: continue
   apps[ident]=''.join(c for c in title if c.isprintable())[:64] if (title and shown and application and runnable) else None
 items=sorted(([i,n] for i,n in apps.items() if n),key=lambda x:x[1].lower())[:400]
 encoded=json.dumps(items,separators=(',',':')).encode()
 while len(encoded)>60000 and items: items=items[:-20]; encoded=json.dumps(items,separators=(',',':')).encode()
 sys.stdout.buffer.write(encoded)
elif kind==18:
 # Start one application by desktop-entry id, as a child of the compositor so it outlives this channel.
 if not any(os.path.isfile(os.path.join(d,'applications',identity+'.desktop')) for d in data_dirs()): raise RuntimeError('application not found')
 command='uwsm-app -- '+identity+'.desktop' if shutil.which('uwsm-app') else 'gtk-launch '+identity
 try: run(['hyprctl','dispatch','exec',command])
 except RuntimeError: run(['hyprctl','dispatch','hl.dsp.exec_cmd("%s")'%command])
elif kind==19:
 # Bring one workspace onto this session's phone-sized screen and show it there.
 ws,name=identity.split('/',1); ws=int(ws)
 gliff_screen(name)
 spaces={int(w['id']):w for w in query('workspaces')}
 if ws<1 or ws not in spaces: raise RuntimeError('workspace no longer exists')
 if spaces[ws]['monitor']!=name: move_workspace(ws,name)
 focus('workspace',str(ws))
elif kind==20:
 # Bring one window onto the workspace the phone-sized screen shows, then focus it.
 address,name=identity.split('/',1)
 screen,_=gliff_screen(name)
 if address not in [c['address'] for c in query('clients') if c.get('mapped')]: raise RuntimeError('window no longer exists')
 ws=int(screen['activeWorkspace']['id'])
 if ws<1: raise RuntimeError('phone-sized screen shows no regular workspace')
 dispatch(['movetoworkspacesilent','%d,address:%s'%(ws,address)],'hl.dsp.window.move({ workspace = "%d", follow = false, window = "address:%s" })'%(ws,address))
 focus('window','address:'+address)
elif kind==21:
 # Return every regular workspace on the phone-sized screen to a real monitor: the focused one,
 # else the leftmost. Gliff removes the screen itself when the session ends; this never does.
 screen,monitors=gliff_screen(identity)
 real=[m for m in monitors if not GLIFF.fullmatch(m['name']) and not m['name'].startswith('HEADLESS-') and m['name']!='FALLBACK' and NAME.fullmatch(m['name'])]
 if not real: raise RuntimeError('no other monitor to return to')
 home=([m for m in real if m.get('focused')] or sorted(real,key=lambda m:(m.get('x',0),m.get('y',0))))[0]['name']
 for w in sorted(query('workspaces'),key=lambda w:int(w['id'])):
  if w['monitor']==identity and int(w['id'])>0: move_workspace(int(w['id']),home)
elif kind==22:
 # Before mirroring: wake displays that idle or the lock screen switched off, as a key press
 # would, then wait (bounded) until the real monitors are lit and stop hotplugging. A waking
 # monitor can drop and re-add its output; a capture started before that ends with it.
 import time
 def real(): return [m for m in query('monitors') if not m.get('disabled') and m['name']!='FALLBACK' and not GLIFF.fullmatch(m['name']) and not m['name'].startswith('HEADLESS-')]
 lit=lambda ms: bool(ms) and all(m.get('dpmsStatus',True) for m in ms)
 before=real()
 if lit(before): sys.stdout.write('awake'); sys.exit(0)
 dispatch(['dpms','on'],'hl.dsp.dpms({ action = "on" })')
 # With no physical monitor connected (one in deep standby can drop its link; Hyprland then
 # shows FALLBACK) only a short wait for it to return is useful; the mirror uses what exists.
 deadline=time.monotonic()+(6 if before else 2); seen=None; since=time.monotonic()
 while time.monotonic()<deadline:
  time.sleep(0.25); ms=real(); names=sorted(m['name'] for m in ms)
  if names!=seen: seen=names; since=time.monotonic()
  elif lit(ms) and time.monotonic()-since>=1.5: sys.stdout.write('woke'); sys.exit(0)
 sys.stdout.write('asleep' if before or real() else 'fallback')
else: raise RuntimeError('unsupported action')
