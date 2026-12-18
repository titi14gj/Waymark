"""Copy only the Apple DDI payloads used by this local build."""
import plistlib, shutil, sys
from pathlib import Path
src=Path('/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore').resolve()
dst=Path(sys.argv[1])
manifest=plistlib.loads((src/'BuildManifest.plist').read_bytes())
identity=next(i for i in manifest['BuildIdentities'] if i['Info'].get('Variant','').endswith('Developer Disk Image Cryptex'))
names=['BuildManifest.plist']+[identity['Manifest']['Cryptex1,'+key]['Info']['Path'] for key in ['GenericDmg','GenericTrustCache','CryptexInfoPlist','GenericVolume']]
for name in names:
    f=(src/name).resolve()
    if src not in f.parents or not f.is_file() or '..' in Path(name).parts or Path(name).is_absolute(): raise ValueError(name)
    out=dst/name
    out.parent.mkdir(parents=True,exist_ok=True)
    shutil.copyfile(f,out)
print('Local DDI verified and copied:',len(names),'files')
