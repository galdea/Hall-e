#!/usr/bin/env bash
# Reproducible, unsigned iPhone archive for the existing Mac + iOS App Store Connect record.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
work="$(mktemp -d "$PWD/dist/ios-archive.XXXXXX")"
cd "$work"
mkdir -p Imba.xcodeproj Assets.xcassets/AppIcon.appiconset Fonts
cp ../../ios/*.swift .
cp ../../Sources/HallE/Resources/Grafito/{ImbaContextSans.ttf,OFL.txt} Fonts/
icon=Assets.xcassets/AppIcon.appiconset/AppIcon.png
if command -v ffmpeg >/dev/null 2>&1; then
  ffmpeg -v error -i ../../docs/store/android/imba-context-play-icon-512.png -vf scale=1024:1024:flags=lanczos,format=rgb24 -frames:v 1 "$icon"
else
  # Flatten to opaque 1024x1024 RGB PNG via CoreGraphics when ffmpeg is absent.
  swift - "$icon" <<'SWIFT'
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let outPath = CommandLine.arguments[1]
let srcURL = URL(fileURLWithPath: "../../docs/store/android/imba-context-play-icon-512.png")
guard let img = NSImage(contentsOf: srcURL),
      let cgImg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("Could not load icon PNG")
}
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.interpolationQuality = .high
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: size, height: size))
let outCG = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, outCG, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("Could not write PNG") }
SWIFT
fi
sips -g hasAlpha "$icon" | grep -q 'hasAlpha: no'
python3 - <<'PY'
import glob,json,plistlib,time
from pathlib import Path
info={"author":"xcode","version":1}
Path('Assets.xcassets/Contents.json').write_text(json.dumps(dict(info=info)))
Path('Assets.xcassets/AppIcon.appiconset/Contents.json').write_text(json.dumps(dict(info=info,images=[dict(filename='AppIcon.png',idiom='universal',platform='ios',size='1024x1024')])))
p=plistlib.loads(Path('../../ios/Info.plist').read_bytes())
p.pop('CFBundleIcons',None)
p.update(CFBundleIdentifier='$(PRODUCT_BUNDLE_IDENTIFIER)', CFBundleVersion='$(CURRENT_PROJECT_VERSION)',HALLEAccountOrigin='https://halle-account.hall-e-production.workers.dev',ITSAppUsesNonExemptEncryption=False)
Path('Info.plist').write_bytes(plistlib.dumps(p))
objects={}
def obj(isa,**kw):
    key='%024X'%(len(objects)+1)
    objects[key]=dict(isa=isa,**kw)
    return key
def configs(**settings):
    ids=[obj('XCBuildConfiguration',name=name,buildSettings=settings) for name in ['Debug','Release']]
    return obj('XCConfigurationList',buildConfigurations=ids,defaultConfigurationIsVisible='0',defaultConfigurationName='Release')
def group(children):
    return obj('PBXGroup',children=children,sourceTree='<group>')
app=obj('PBXFileReference',explicitFileType='wrapper.application',path='Imba.app',sourceTree='BUILT_PRODUCTS_DIR')
products=group([app])
refs=[]
def phase(kind,items):
    files=[]
    for path,typ in items:
        ref=obj('PBXFileReference',path=path,lastKnownFileType=typ,sourceTree='<group>')
        refs.append(ref)
        files.append(obj('PBXBuildFile',fileRef=ref))
    return obj(kind,buildActionMask='2147483647',files=files,runOnlyForDeploymentPostprocessing='0')
phases=[phase('PBXSourcesBuildPhase',[(s,'sourcecode.swift') for s in sorted(glob.glob('*.swift'))]),
        phase('PBXFrameworksBuildPhase',[]),phase('PBXResourcesBuildPhase',[('Assets.xcassets','folder.assetcatalog'),('Fonts','folder')])]
config=configs(PRODUCT_BUNDLE_IDENTIFIER='cl.gabriel.hall-e',PRODUCT_NAME='Imba',INFOPLIST_FILE='Info.plist',
               CURRENT_PROJECT_VERSION=str(int(time.time())),ASSETCATALOG_COMPILER_APPICON_NAME='AppIcon',
               TARGETED_DEVICE_FAMILY='1',SWIFT_VERSION='5.0',DEBUG_INFORMATION_FORMAT='dwarf-with-dsym',SKIP_INSTALL='NO')
target=obj('PBXNativeTarget',name='Imba',productName='Imba',productReference=app,productType='com.apple.product-type.application',buildConfigurationList=config,buildPhases=phases,dependencies=[],buildRules=[])
root=obj('PBXProject',buildConfigurationList=configs(SDKROOT='iphoneos',IPHONEOS_DEPLOYMENT_TARGET='17.0'),compatibilityVersion='Xcode 14.0',developmentRegion='en',knownRegions=['en','Base'],mainGroup=group(refs+[products]),productRefGroup=products,projectDirPath='',projectRoot='',targets=[target])
Path('Imba.xcodeproj/project.pbxproj').write_bytes(plistlib.dumps(dict(archiveVersion='1',objectVersion='56',classes={},objects=objects,rootObject=root)))
PY
plutil -lint Imba.xcodeproj/project.pbxproj
xcodebuild -project Imba.xcodeproj -list
echo "iOS project at $work/Imba.xcodeproj"
if [[ "${1:-}" == "--project-only" ]]; then exit 0; fi
xcodebuild -project Imba.xcodeproj -scheme Imba -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$work/DerivedData" -archivePath "$work/Imba.xcarchive" CODE_SIGNING_ALLOWED=NO archive
app=Imba.xcarchive/Products/Applications/Imba.app
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = cl.gabriel.hall-e
test -s "$app/Assets.car"
test -s "$app/Fonts/ImbaContextSans.ttf"
echo "Unsigned archive at $work/Imba.xcarchive"
