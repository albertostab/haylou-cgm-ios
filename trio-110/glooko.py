"""Reproducible, fail-closed overlay for the pinned Trio 1.1.0 lab build."""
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
verify(git(root,'rev-parse','HEAD'),'3491b2b12894cabc5701f9b036be00e25c685485')
verify(git(kit,'rev-parse','HEAD'),'076d8f3938de373a504c6c2f49de0c56ebc26e2e')
verify(git(root/'LoopKit','rev-parse','HEAD'),'15324ca44037c1755e8ab6a0b1579774c0ddf757')
verify(git(root/'OmnipodKit','rev-parse','HEAD'),'4aee9d373be6ebf343102e67313067b118b213e9')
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
# The current service and LoopKit both use async throws. Fail on partial rejection.
replace('GlookoServiceKit/GlookoServiceKit/Data/Classic/GlookoClassicAPI.swift',
        'if outcome.accepted == 0, let refusal = outcome.refusals.first',
        'if let refusal = outcome.refusals.first')
replace('GlookoServiceKit/GlookoServiceKit/Service/GlookoService.swift',
        'GlookoLog.upload.error("upload failed: \\(message, privacy: .public)")',
        'GlookoLog.upload.error("Upload failed")')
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
replace(dev,'                    lastEventDate = queryDate\n                }\n                completion(nil)',
        '''                    lastEventDate = queryDate\n                }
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
