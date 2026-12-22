import subprocess,sys
subprocess.run(['jig','session','start','--model','fake'],stdout=subprocess.DEVNULL,check=True); print('pong')
