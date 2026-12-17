"""Reproducible, fail-closed overlay for the pinned Trio 1.0.2 lab build."""
from pathlib import Path
import subprocess as sp
import sys
import hashlib
import json

root = Path(sys.argv[1]).resolve()
base = Path(__file__).parent
kit = root / 'GlookoServiceKit'
def git(repo, *args):
    return sp.check_output(['git', *args], cwd=repo).decode().strip()
def verify(value, expected):
    if value != expected:
        raise RuntimeError(f'Unexpected input {value!r} vs {expected!r}')
verify(git(root,'rev-parse','HEAD'),'0b29cd53415e7f0e668677749cad8daf81c68c2f')
verify(git(kit,'rev-parse','HEAD'),'076d8f3938de373a504c6c2f49de0c56ebc26e2e')
verify(git(root/'LoopKit','rev-parse','HEAD'),'f974241f5f25053d51da3e80833c85b13c387e6f')
verify(git(root/'OmnipodKit','rev-parse','HEAD'),'043b91dbf1958d26c55d927a6a8d651bc91f208d')
verify(git(root,'diff','HEAD','--name-only'),'')
verify(git(kit,'diff','HEAD','--name-only'),'')
changes={}
def put(p,s):
    p.write_text(s,encoding='utf8',newline='\n')
    changes[str(p.relative_to(root)).replace('\\','/')]=hashlib.sha256(p.read_bytes()).hexdigest()
def replace(f,old,new):
    p=root/f
    s=p.read_text(encoding='utf8')
    verify(s.count(old),1)
    put(p,s.replace(old,new))
# Use public HealthKit units without depending on newer LoopKit extension visibility.
for name in ['Data/Classic/GlookoClassicBackend', 'Data/XT/GlookoXTBackend', 'Domain/CSV/GlookoLibreViewCSV', 'Domain/IBF/GlookoIBFGenerator']:
    f='GlookoServiceKit/GlookoServiceKit/'+name+'.swift'
    if '/IBF/' not in name:
        replace(f,'doubleValue(for: .milligramsPerDeciliter)','doubleValue(for: HKUnit(from: "mg/dL"))')
    if '/CSV/' not in name:
        replace(f,'doubleValue(for: .gram)','doubleValue(for: HKUnit.gram())')
# Adapt only the service's LoopKit interface. Keep corrected Classic encoding and date handling.
compat='94547d366455fa22e4d30de631fd51e4dc7ba4d6'
for name in ['GlookoService','GlookoService+Auth','GlookoService+Alerts']:
    rel='GlookoServiceKit/Service/'+name+'.swift'
    src=git(kit,'show',compat+':'+rel)+'\n'
    if name=='GlookoService':
        verify(src.count('carbs: carbs, now: now)'),1)
        src=src.replace('carbs: carbs, now: now)','carbs: carbs, therapy: nil, now: now)')
        src=src.replace('GlookoLog.upload.error("upload failed: \\(message, privacy: .public)")','GlookoLog.upload.error("Upload failed")')
    put(kit/rel,src)
proj=root/'Trio.xcodeproj/project.pbxproj'
lines=proj.read_text(encoding='utf8').splitlines(keepends=True)
out=[]
for line in lines:
    out.append(line)
    if 'TidepoolServiceKit.framework' in line:
        new=line.replace('TidepoolServiceKit.framework','GlookoServiceKit.framework')
        for n,ident in enumerate(['3B4BA7882D8DC0EC0069D5B8','3B4BA78E2D8DC0EC0069D5B8','3B4BA78F2D8DC0EC0069D5B8']):
            new=new.replace(ident,'C10C0000000000000000000'+str(n+1))
        if '3B4BA7' in new: raise RuntimeError('unexpected framework ID')
        out.append(new)
verify(len(out)-len(lines),6)
put(proj,''.join(out))
ref='   <FileRef\n      location = "group:TidepoolService/TidepoolService.xcodeproj">\n   </FileRef>'
replace('Trio.xcworkspace/contents.xcworkspacedata',ref,ref+'\n'+ref.replace('TidepoolService','GlookoServiceKit'))
# Observer runs only after successful storage and pump callback. No new pump commands.
dev='Trio/Sources/APS/DeviceDataManager.swift'
replace(dev,'        _: PumpManager,\n        hasNewPumpEvents events:', '        _ sourceManager: PumpManager,\n        hasNewPumpEvents events:')
replace(dev,'        pumpEventsTask = Task { [previousBatch = pumpEventsTask] in',
        '        let isPodSource = sourceManager is OmniPumpManager\n        pumpEventsTask = Task { [previousBatch = pumpEventsTask] in')
replace(dev,'                lastEventDate = events.last?.date\n                completion(nil)',
        '''                lastEventDate = events.last?.date
                completion(nil)
                if isPodSource {
                    Task { @MainActor in TrioGlookoLink.shared.observe(events) }
                }''')
view='Trio/Sources/Modules/Settings/View/Subviews/ServicesView.swift'
anchor='                    Text("Tidepool").navigationLink(to: .tidepoolConfig, from: self)'
replace(view,anchor,anchor+'\n                    NavigationLink("Glooko · Test") { TrioGlookoSettings() }')
put(root/view,(root/view).read_text(encoding='utf8')+'\n'+(base/'TrioGlooko.swift').read_text(encoding='utf8'))
verify(set(git(root,'diff','HEAD','--name-only').splitlines()),{view,dev,'Trio.xcodeproj/project.pbxproj','Trio.xcworkspace/contents.xcworkspacedata'})
print(json.dumps(changes,indent=2))
