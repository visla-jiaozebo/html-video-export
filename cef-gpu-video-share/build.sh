#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 6
app="$PWD/build/CEFGPUVideo.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
cp build/CEFGPUVideo "$app/Contents/MacOS/CEFGPUVideo"
cefdir=$(find -L "$PWD/vendor" -maxdepth 1 -name 'cef_binary*_minimal' -type d -print -quit)
ditto "$cefdir/Release/Chromium Embedded Framework.framework" "$app/Contents/Frameworks/Chromium Embedded Framework.framework"
python3 - "$app" "$PWD/build/CEFHelper" <<'PY'
import pathlib, plistlib, shutil, sys
app=pathlib.Path(sys.argv[1]); helper=pathlib.Path(sys.argv[2]); (app/'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable':'CEFGPUVideo','CFBundleIdentifier':'local.cefgpuvideo.demo','CFBundleName':'CEFGPUVideo','CFBundlePackageType':'APPL','LSBackgroundOnly':True,'NSHighResolutionCapable':True}))
for suffix in ('',' (GPU)',' (Renderer)',' (Plugin)',' (Alerts)'):
 name='CEFGPUVideo Helper'+suffix; folder=app/'Contents/Frameworks'/f'{name}.app'/'Contents'; (folder/'MacOS').mkdir(parents=True,exist_ok=True);shutil.copy2(helper,folder/'MacOS'/name);(folder/'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable':name,'CFBundleIdentifier':'local.cefgpuvideo.helper'+suffix.replace(' ','').replace('(','').replace(')','').lower(),'CFBundleName':name,'CFBundlePackageType':'APPL','LSBackgroundOnly':True}))
PY
codesign --force --deep --sign - "$app" >/dev/null 2>&1
