#!/usr/bin/env python3
"""Generate a dependency-free Xcode app + camera system extension project."""
import hashlib
import pathlib
import json

root = pathlib.Path(__file__).resolve().parents[1]
objects = {}

def uid(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()

def add(object_key, **value):
    key = uid(object_key)
    objects[key] = value
    return key

def configurations(name, settings):
    values = []
    for mode in ('Debug', 'Release'):
        build = dict(settings)
        build.update(SWIFT_OPTIMIZATION_LEVEL='-Onone' if mode == 'Debug' else '-O',
                     DEBUG_INFORMATION_FORMAT='dwarf' if mode == 'Debug' else 'dwarf-with-dsym')
        values.append(add(name+mode, isa='XCBuildConfiguration', buildSettings=build, name=mode))
    return add(name+'ConfigList', isa='XCConfigurationList', buildConfigurations=values,
               defaultConfigurationIsVisible=0, defaultConfigurationName='Debug')

groups = []
phases = {}
for name, files in (
    ('App', sorted((root/'Sources').rglob('*.swift')) + [root/'Sources/PeerCamCrypto/PeerCamCrypto.c']),
    ('Extension', sorted((root/'CameraExtension').glob('*.swift')) + [root/'Sources/PeerCamCore/VideoResolution.swift', root/'Sources/PeerCamCore/CameraConfiguration.swift'])
):
    refs, builds = [], []
    for file in files:
        path = str(file.relative_to(root))
        ref = add(name+path, isa='PBXFileReference', lastKnownFileType='sourcecode.c.c' if file.suffix == '.c' else 'sourcecode.swift', path=path, sourceTree='SOURCE_ROOT')
        refs.append(ref)
        builds.append(add(name+path+'Build', isa='PBXBuildFile', fileRef=ref))
    groups.append(add(name+'Group', isa='PBXGroup', children=refs, name=name, sourceTree='<group>'))
    phases[name] = add(name+'Sources', isa='PBXSourcesBuildPhase', buildActionMask=2147483647, files=builds, runOnlyForDeploymentPostprocessing=0)

app_product = add('AppProduct', isa='PBXFileReference', explicitFileType='wrapper.application', path='PeerCam.app', sourceTree='BUILT_PRODUCTS_DIR')
ext_product = add('ExtensionProduct', isa='PBXFileReference', explicitFileType='wrapper.system-extension', path='com.peercam.PeerCam.CameraExtension.systemextension', sourceTree='BUILT_PRODUCTS_DIR')
groups.append(add('Products', isa='PBXGroup', children=[app_product, ext_product], name='Products', sourceTree='<group>'))
main_group = add('MainGroup', isa='PBXGroup', children=groups, sourceTree='<group>')

common = dict(MACOSX_DEPLOYMENT_TARGET='14.0', SWIFT_VERSION='5.0', SDKROOT='macosx',
              ALWAYS_SEARCH_USER_PATHS='NO',
              REGISTER_APP_GROUPS='YES',
              CODE_SIGN_STYLE='Automatic', CODE_SIGN_IDENTITY='Apple Development', ENABLE_HARDENED_RUNTIME='YES',
              SWIFT_EMIT_LOC_STRINGS='NO', GENERATE_INFOPLIST_FILE='NO', CURRENT_PROJECT_VERSION='21', MARKETING_VERSION='0.3.0')
ext_settings = dict(common, PRODUCT_BUNDLE_IDENTIFIER='com.peercam.PeerCam.CameraExtension',
                    PRODUCT_NAME='com.peercam.PeerCam.CameraExtension', EXECUTABLE_NAME='PeerCamCamera',
                    INFOPLIST_FILE='Config/Extension-Info.plist', CODE_SIGN_ENTITLEMENTS='Config/Extension.entitlements',
                    SKIP_INSTALL='YES', APPLICATION_EXTENSION_API_ONLY='YES',
                    SYSTEM_EXTENSION_API_ONLY='YES', LD_RUNPATH_SEARCH_PATHS='$(inherited) @executable_path/../Frameworks')
ext_target = add('ExtensionTarget', isa='PBXNativeTarget', name='PeerCamCamera',
    buildConfigurationList=configurations('Extension', ext_settings), buildPhases=[phases['Extension']],
    buildRules=[], dependencies=[], productName='PeerCamCamera', productReference=ext_product,
    productType='com.apple.product-type.system-extension')
embed_file = add('EmbedExtensionFile', isa='PBXBuildFile', fileRef=ext_product, settings={'ATTRIBUTES':['CodeSignOnCopy','RemoveHeadersOnCopy']})
embed_phase = add('EmbedExtension', isa='PBXCopyFilesBuildPhase', buildActionMask=2147483647,
    dstPath='$(CONTENTS_FOLDER_PATH)/Library/SystemExtensions', dstSubfolderSpec=16,
    files=[embed_file], name='Embed System Extensions', runOnlyForDeploymentPostprocessing=0)
proxy = add('ExtensionProxy', isa='PBXContainerItemProxy', containerPortal=uid('Project'), proxyType=1, remoteGlobalIDString=ext_target, remoteInfo='PeerCamCamera')
dependency = add('ExtensionDependency', isa='PBXTargetDependency', target=ext_target, targetProxy=proxy)
app_settings = dict(common, PRODUCT_BUNDLE_IDENTIFIER='com.peercam.PeerCam', PRODUCT_NAME='PeerCam',
                    INFOPLIST_FILE='Config/App-Info.plist', CODE_SIGN_ENTITLEMENTS='Config/App.entitlements',
                    HEADER_SEARCH_PATHS='$(inherited) $(SRCROOT)/Vendor/BoringSSL/include $(SRCROOT)/Sources/PeerCamCrypto/include',
                    SWIFT_INCLUDE_PATHS='$(inherited) $(SRCROOT)/Sources/PeerCamCrypto/include',
                    OTHER_LDFLAGS=['$(inherited)', '$(SRCROOT)/Vendor/BoringSSL/lib/libcrypto.a', '-lc++'],
                    LD_RUNPATH_SEARCH_PATHS='$(inherited) @executable_path/../Frameworks')
license_ref = add('CryptoLicense', isa='PBXFileReference', lastKnownFileType='text', path='Vendor/BoringSSL/LICENSE', sourceTree='SOURCE_ROOT')
license_build = add('CryptoLicenseBuild', isa='PBXBuildFile', fileRef=license_ref)
icon_ref = add('AppIcon', isa='PBXFileReference', lastKnownFileType='image.icns', path='Config/PeerCam.icns', sourceTree='SOURCE_ROOT')
icon_build = add('AppIconBuild', isa='PBXBuildFile', fileRef=icon_ref)
resources_phase = add('AppResources', isa='PBXResourcesBuildPhase', buildActionMask=2147483647, files=[license_build, icon_build], runOnlyForDeploymentPostprocessing=0)
app_target = add('AppTarget', isa='PBXNativeTarget', name='PeerCam',
    buildConfigurationList=configurations('App', app_settings), buildPhases=[phases['App'],resources_phase,embed_phase],
    buildRules=[], dependencies=[dependency], productName='PeerCam', productReference=app_product,
    productType='com.apple.product-type.application')
project = add('Project', isa='PBXProject', attributes={'LastUpgradeCheck':'2700','BuildIndependentTargetsInParallel':'YES',
    'TargetAttributes':{app_target:{'CreatedOnToolsVersion':'27.0','SystemCapabilities':{'com.apple.SystemExtension':{'enabled':1},'com.apple.Sandbox':{'enabled':1}}}, ext_target:{'CreatedOnToolsVersion':'27.0'}}},
    buildConfigurationList=configurations('Project', {'MACOSX_DEPLOYMENT_TARGET':'14.0','SWIFT_VERSION':'5.0'}),
    compatibilityVersion='Xcode 14.0', developmentRegion='en', hasScannedForEncodings=0,
    knownRegions=['en','Base'], mainGroup=main_group, productRefGroup=uid('Products'), projectDirPath='', projectRoot='', targets=[app_target,ext_target])

def serialize(value, indent=0):
    if isinstance(value, dict):
        return '{\n' + ''.join('\t'*(indent+1)+json.dumps(k)+' = '+serialize(v,indent+1)+';\n' for k,v in value.items()) + '\t'*indent + '}'
    if isinstance(value, list):
        return '(' + ', '.join(serialize(v,indent) for v in value) + ')'
    if isinstance(value, int): return str(value)
    return json.dumps(value)

folder=root/'PeerCam.xcodeproj'
folder.mkdir(exist_ok=True)
(folder/'project.pbxproj').write_text('// !$*UTF8*$!\n'+serialize({'archiveVersion':1,'classes':{},'objectVersion':56,'objects':objects,'rootObject':project})+'\n')
schemes=folder/'xcshareddata'/'xcschemes'
schemes.mkdir(parents=True,exist_ok=True)
ref=f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{app_target}" BuildableName="PeerCam.app" BlueprintName="PeerCam" ReferencedContainer="container:PeerCam.xcodeproj"/>'
(schemes/'PeerCam.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ref}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''')
print(folder)
