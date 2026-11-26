from pathlib import Path
import hashlib
import copy
import json
import shutil
import sys
import os
import xml.etree.ElementTree as ET
import plistlib

ROOT = Path(__file__).resolve().parents[1]


def uid(value):
    return hashlib.sha256(value.encode()).hexdigest()[:24].upper()


def quote(value):
    return json.dumps(str(value), ensure_ascii=False)


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() and path.read_text() == text:
        return
    temporary = path.with_name('.' + path.name + '.generated')
    temporary.write_text(text)
    temporary.replace(path)


def generate():
    if '--sync-workspace-sources' in sys.argv:
        handoff = ROOT.parent / 'airmai-card-companion/Sources/AirmaiCardCore/CardAppHandoff.swift'
        write(ROOT / 'Sources/Core/CardAppHandoff.swift', handoff.read_text())
        from sync_chart_preview import sync
        sync()
    personal_team = '--personal-team' in sys.argv
    built_in_tunnel = '--built-in-tunnel' in sys.argv
    if personal_team and built_in_tunnel:
        raise SystemExit('--personal-team uses LocalDevVPN; it cannot include --built-in-tunnel.')
    project_name = 'AirmaiDXPersonal.xcodeproj' if personal_team else 'AirmaiDXiOS.xcodeproj'
    build_number = '17' if personal_team else '12'
    objects = {}
    stik_source = ROOT / 'Engine/Madeira/app/Frameworks/StikJIT.xcframework/ios-arm64/StikJIT.framework'
    stik_staged = ROOT / 'build/local-jit-framework/StikJIT.framework'
    shutil.copytree(stik_source, stik_staged, dirs_exist_ok=True)
    (stik_staged / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleExecutable': 'StikJIT', 'CFBundleIdentifier': 'com.airmai.stikjit',
        'CFBundleName': 'StikJIT', 'CFBundlePackageType': 'FMWK',
        'CFBundleShortVersionString': '1.0', 'CFBundleVersion': '1',
        'MinimumOSVersion': '17.4', 'CFBundleSupportedPlatforms': ['iPhoneOS']
    }))
    wine_runtime = '--wine-runtime' in sys.argv
    if wine_runtime and '--use-release-resources' not in sys.argv:
        # The original IPA payload is a separate copy, not a symlink into the
        # runtime source tree. Stage the rebuilt compatibility modules so the
        # app does not silently ship their original IPA copies.
        for name in ['ntdll.dll', 'iphlpapi.dll', 'ws2_32.dll', 'winhttp.dll']:
            source = ROOT / 'Engine/Madeira/app/Madeira/arm64ec-windows' / name
            destination = ROOT / 'Payload/Madeira.app/arm64ec-windows' / name
            if not source.is_file() or not destination.parent.is_dir():
                raise SystemExit('Missing Wine runtime module or extracted runtime payload: ' + name)
            if not destination.exists() or destination.read_bytes() != source.read_bytes():
                shutil.copy2(source, destination)
        # Wine chooses the active code page from the device locale. Shipping
        # only Western tables makes CP_ACP conversions fail on Chinese/Japanese
        # devices, even before the Windows executable reaches its entry point.
        nls_source = ROOT / 'Engine/Madeira/wine/nls'
        nls_destination = ROOT / 'Payload/Madeira.app/nls'
        tables = sorted(nls_source.glob('*.nls'))
        if not tables or not all((nls_source / name).is_file() for name in
                                 ['c_932.nls', 'c_936.nls', 'c_949.nls', 'c_950.nls']):
            raise SystemExit('Missing Wine locale tables in pinned source tree: ' + str(nls_source))
        nls_destination.mkdir(parents=True, exist_ok=True)
        for source in tables:
            destination = nls_destination / source.name
            if not destination.exists() or destination.read_bytes() != source.read_bytes():
                shutil.copy2(source, destination)

    def obj(key, isa, **fields):
        identifier = uid(key)
        objects[identifier] = {'isa': isa, **fields}
        return identifier

    def files(folder, compile_sources):
        children, builds = [], []
        for path in sorted((ROOT / folder).glob('*.swift')):
            reference = obj('file:' + str(path.relative_to(ROOT)), 'PBXFileReference',
                            lastKnownFileType='sourcecode.swift', path=path.name, sourceTree='<group>')
            children.append(reference)
            if compile_sources:
                builds.append(obj('build:' + str(path.relative_to(ROOT)), 'PBXBuildFile', fileRef=reference))
        group = obj('group:' + folder, 'PBXGroup', children=children, path=folder, sourceTree='<group>')
        return group, builds

    app_group, app_sources = files('Sources/App', True)
    preview_group, preview_sources = files('Sources/EditorPreview', True)
    app_sources += preview_sources
    jit_group, jit_sources = files('Sources/JITShared', True)
    app_sources += jit_sources
    helper_group, helper_sources = files('Sources/JITHelper', True)
    helper_sources += [obj('jit-helper-message-build', 'PBXBuildFile',
                          fileRef=objects[jit_sources[0]]['fileRef'])]
    core_group, core_sources = files('Sources/Core', True)
    test_group, test_sources = files('Tests/CoreTests', True)
    native_file = obj('native-fex-probe', 'PBXFileReference', lastKnownFileType='sourcecode.cpp.objcpp',
                      path='FEXProbe.mm', sourceTree='<group>')
    native_group = obj('group:Sources/Native', 'PBXGroup', children=[native_file], path='Sources/Native', sourceTree='<group>')
    app_sources.append(obj('native-fex-probe-build', 'PBXBuildFile', fileRef=native_file))
    wine_file = obj('native-wine-runtime', 'PBXFileReference', lastKnownFileType='sourcecode.cpp.objcpp',
                    path='WineRuntime.mm', sourceTree='<group>')
    objects[native_group]['children'].append(wine_file)
    app_sources.append(obj('native-wine-runtime-build', 'PBXBuildFile', fileRef=wine_file))

    info = obj('info', 'PBXFileReference', lastKnownFileType='text.plist.xml', path='Info.plist', sourceTree='<group>')
    entitlements = obj('entitlements', 'PBXFileReference', lastKnownFileType='text.plist.entitlements', path='AirmaiDXiOS.entitlements', sourceTree='<group>')
    objects[app_group]['children'] += [info, entitlements]
    objects[app_group]['children'].append(obj('personal-entitlements', 'PBXFileReference',
        lastKnownFileType='text.plist.entitlements', path='AirmaiDXPersonal.entitlements', sourceTree='<group>'))
    readme = obj('readme', 'PBXFileReference', lastKnownFileType='net.daringfireball.markdown', path='README.md', sourceTree='<group>')
    notice = obj('license-notice', 'PBXFileReference', lastKnownFileType='net.daringfireball.markdown', path='LICENSE-NOTICE.md', sourceTree='<group>')
    licenses = obj('licenses-folder', 'PBXFileReference', lastKnownFileType='folder', path='Resources/Licenses', sourceTree='<group>')
    licenses_build = obj('licenses-build', 'PBXBuildFile', fileRef=licenses)
    app_icon = obj('app-icon', 'PBXFileReference', lastKnownFileType='folder.iconcomposer.icon',
                   path='Resources/AppIcon.icon', sourceTree='SOURCE_ROOT')
    app_icon_build = obj('app-icon-build', 'PBXBuildFile', fileRef=app_icon)
    objects[app_group]['children'].append(app_icon)
    preview_assets = obj('preview-assets', 'PBXFileReference', lastKnownFileType='folder.assetcatalog',
                         path='Resources/PreviewAssets.xcassets', sourceTree='SOURCE_ROOT')
    objects[app_group]['children'].append(preview_assets)
    localization_resources = [obj('preview-assets-build', 'PBXBuildFile', fileRef=preview_assets)]
    for table in ['Localizable', 'InfoPlist']:
        catalog = obj('catalog:' + table, 'PBXFileReference', lastKnownFileType='text.json.xcstrings',
                      path='Resources/' + table + '.xcstrings', sourceTree='SOURCE_ROOT')
        objects[app_group]['children'].append(catalog)
        localization_resources.append(obj('catalog-build:' + table, 'PBXBuildFile', fileRef=catalog))
    mod_help = obj('mod-help-folder', 'PBXFileReference', lastKnownFileType='folder',
                   path='Resources/ModHelp', sourceTree='SOURCE_ROOT')
    objects[app_group]['children'].append(mod_help)
    localization_resources.append(obj('mod-help-build', 'PBXBuildFile', fileRef=mod_help))
    runtime_resources = []
    if wine_runtime:
        probes = obj('runtime-probes', 'PBXFileReference', lastKnownFileType='folder',
                     path='Resources/RuntimeProbes', sourceTree='SOURCE_ROOT')
        objects[native_group]['children'].append(probes)
        runtime_resources.append(obj('runtime-probes-build', 'PBXBuildFile', fileRef=probes))
        for name in ['aarch64-windows', 'arm64ec-windows', 'nls', 'prefix-template.tar.gz', 'cacert.pem']:
            path = ROOT / 'Payload/Madeira.app' / name
            if not path.exists():
                raise SystemExit('Missing Wine runtime resource: ' + str(path))
            ref = obj('runtime:' + name, 'PBXFileReference', lastKnownFileType='folder' if path.is_dir() else 'file',
                      path='Payload/Madeira.app/' + name, sourceTree='<group>')
            objects[native_group]['children'].append(ref)
            # Paths here are relative to the project root, not Sources/Native.
            objects[ref]['sourceTree'] = 'SOURCE_ROOT'
            runtime_resources.append(obj('runtime-build:' + name, 'PBXBuildFile', fileRef=ref))

    app_product = obj('app-product', 'PBXFileReference', explicitFileType='wrapper.application', path='AirmaiDX.app', sourceTree='BUILT_PRODUCTS_DIR')
    core_product = obj('core-product', 'PBXFileReference', explicitFileType='wrapper.framework', path='AirmaiDXRuntimeCore.framework', sourceTree='BUILT_PRODUCTS_DIR')
    test_product = obj('test-product', 'PBXFileReference', explicitFileType='wrapper.cfbundle', path='AirmaiDXRuntimeCoreTests.xctest', sourceTree='BUILT_PRODUCTS_DIR')
    products = obj('products', 'PBXGroup', name='Products', children=[app_product, core_product, test_product], sourceTree='<group>')
    root = obj('root', 'PBXGroup', children=[app_group, core_group, native_group, test_group, readme, notice, licenses, products], sourceTree='<group>')
    objects[root]['children'] += [jit_group, helper_group, preview_group]

    project_id = uid('project')
    core_target = uid('core-target')

    def dependency(owner):
        proxy = obj(owner + '-core-proxy', 'PBXContainerItemProxy', containerPortal=project_id, proxyType=1,
                    remoteGlobalIDString=core_target, remoteInfo='AirmaiDXRuntimeCore')
        dep = obj(owner + '-core-dependency', 'PBXTargetDependency', target=core_target, targetProxy=proxy)
        link = obj(owner + '-core-link', 'PBXBuildFile', fileRef=core_product)
        return dep, link

    app_dep, app_link = dependency('app')
    test_dep, test_link = dependency('test')

    app_phases = [
        obj('app-sources', 'PBXSourcesBuildPhase', buildActionMask=2147483647, files=app_sources, runOnlyForDeploymentPostprocessing=0),
        obj('app-frameworks', 'PBXFrameworksBuildPhase', buildActionMask=2147483647, files=[app_link], runOnlyForDeploymentPostprocessing=0),
        obj('app-resources', 'PBXResourcesBuildPhase', buildActionMask=2147483647, files=[licenses_build, app_icon_build] + localization_resources + runtime_resources, runOnlyForDeploymentPostprocessing=0)
    ]
    core_phases = [
        obj('core-sources', 'PBXSourcesBuildPhase', buildActionMask=2147483647, files=core_sources, runOnlyForDeploymentPostprocessing=0),
        obj('core-frameworks', 'PBXFrameworksBuildPhase', buildActionMask=2147483647, files=[], runOnlyForDeploymentPostprocessing=0)
    ]
    test_phases = [
        obj('test-sources', 'PBXSourcesBuildPhase', buildActionMask=2147483647, files=test_sources, runOnlyForDeploymentPostprocessing=0),
        obj('test-frameworks', 'PBXFrameworksBuildPhase', buildActionMask=2147483647, files=[test_link], runOnlyForDeploymentPostprocessing=0)
    ]

    def config_list(key, settings, debug=None, release=None):
        configurations = []
        for name, extra in [('Debug', debug or {}), ('Release', release or {})]:
            configurations.append(obj(key + name, 'XCBuildConfiguration', name=name, buildSettings={**settings, **extra}))
        return obj(key, 'XCConfigurationList', buildConfigurations=configurations,
                   defaultConfigurationIsVisible=0, defaultConfigurationName='Release')

    common = {
        'IPHONEOS_DEPLOYMENT_TARGET': '26.0', 'SWIFT_VERSION': '5.0', 'SWIFT_EMIT_LOC_STRINGS': 'YES',
        'CLANG_ENABLE_MODULES': 'YES', 'SUPPORTED_PLATFORMS': ['iphoneos', 'iphonesimulator'],
        'TARGETED_DEVICE_FAMILY': '1,2', 'ENABLE_USER_SCRIPT_SANDBOXING': 'YES'
    }
    project_config = config_list('project-config', common,
        {'SWIFT_OPTIMIZATION_LEVEL': '-Onone', 'DEBUG_INFORMATION_FORMAT': 'dwarf', 'ENABLE_TESTABILITY': 'YES',
         'SWIFT_ACTIVE_COMPILATION_CONDITIONS': ['$(inherited)', 'DEBUG']},
        {'SWIFT_OPTIMIZATION_LEVEL': '-O', 'DEBUG_INFORMATION_FORMAT': 'dwarf-with-dsym'})
    core_config = config_list('core-config', {
        **common, 'PRODUCT_NAME': 'AirmaiDXRuntimeCore', 'PRODUCT_BUNDLE_IDENTIFIER': 'com.airmai.runtime.core',
        'GENERATE_INFOPLIST_FILE': 'YES', 'DEFINES_MODULE': 'YES', 'MACH_O_TYPE': 'staticlib',
        'SKIP_INSTALL': 'YES', 'SWIFT_INSTALL_OBJC_HEADER': 'NO', 'ENABLE_MODULE_VERIFIER': 'NO'
    })
    # Release IPA builds need the same execution backend as tested Debug builds.
    # Only Debug compiles the developer probes and their automatic launch hooks.
    fex_link_flags = ['$(inherited)', '-lairmai_rppairing', '-lc++', '-lFEXCore', '-lFEXCore_Base',
                      '-lJemallocLibs', '-lfmt', '-lcephes_128bit', '-lsoftfloat_3e', '-lxxhash']
    wine_link_flags = [
        '-lAirmaiWineAdapter', '-lwineserver', '-lntdll_unix', '-lwin32u_unix',
        '-ldxmt_combined', '-lgnutls', '-lhogweed', '-lnettle', '-lgmp',
        '-lavformat', '-lavcodec', '-lswresample', '-lavutil', '-lz', '-lresolv', '-lsqlite3',
        '-framework', 'Metal', '-framework', 'QuartzCore', '-framework', 'OpenGLES',
        '-framework', 'IOKit', '-framework', 'MetalFX', '-framework', 'AVFoundation',
        '-framework', 'AudioToolbox', '-framework', 'VideoToolbox', '-framework', 'CoreMedia',
        '-framework', 'CoreVideo', '-framework', 'ImageIO',
    ]
    app_config = config_list('app-config', {
        **common, 'PRODUCT_NAME': 'AirmaiDX', 'PRODUCT_BUNDLE_IDENTIFIER': 'com.airmai.AirmaiDX.runtime',
        'INFOPLIST_FILE': 'Sources/App/Info.plist', 'GENERATE_INFOPLIST_FILE': 'NO',
        'CURRENT_PROJECT_VERSION': build_number,
        'AIRMAI_SIGNING_FLAVOR': 'personal' if personal_team else 'standard',
        'CODE_SIGN_ENTITLEMENTS': ('Sources/App/AirmaiDXPersonal.entitlements' if personal_team
                                   else 'Sources/App/AirmaiDXTunnel.entitlements' if built_in_tunnel
                                   else 'Sources/App/AirmaiDXiOS.entitlements'),
        'CODE_SIGN_STYLE': 'Automatic',
        'DEVELOPMENT_TEAM': os.environ.get('AIRMAIDX_DEVELOPMENT_TEAM', ''),
        'ASSETCATALOG_COMPILER_APPICON_NAME': 'AppIcon',
        'ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS': 'YES',
        'LD_RUNPATH_SEARCH_PATHS': ['$(inherited)', '@executable_path/Frameworks'],
        'SUPPORTS_MACCATALYST': 'NO', 'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD': 'NO',
        'CLANG_CXX_LANGUAGE_STANDARD': 'gnu++20',
        'SWIFT_OBJC_BRIDGING_HEADER': 'Sources/PairingNative/DevicePairing.h',
        'HEADER_SEARCH_PATHS': ['$(inherited)'] + [
            '$(SRCROOT)/Engine/Madeira/FEX/' + path for path in [
                'FEXCore/include', 'FEXHeaderUtils', 'CodeEmitter', 'External/fmt/include',
                'External/range-v3/include', 'External/unordered_dense/include',
                'build-ios', 'build-ios/include', 'build-ios/FEXCore/Source', ''
            ]
        ],
        'LIBRARY_SEARCH_PATHS': ['$(inherited)', '$(SRCROOT)/build/local-pairing', '$(SRCROOT)/build/wine-adapter', '$(SRCROOT)/Engine/Madeira/app/Madeira'] + [
            '$(SRCROOT)/Engine/Madeira/FEX/build-ios/' + path for path in [
                'FEXCore/Source', 'External/fmt', 'External/cephes',
                'External/xxhash/cmake_unofficial', 'External/SoftFloat-3e'
            ]
        ]
    }, debug={
        'GCC_PREPROCESSOR_DEFINITIONS': ['$(inherited)', 'DEBUG=1'] + (['AIRMAI_ENABLE_WINE=1'] if wine_runtime else []),
        'OTHER_LDFLAGS[sdk=iphoneos*]': fex_link_flags + (wine_link_flags if wine_runtime else []),
    }, release=({
        'GCC_PREPROCESSOR_DEFINITIONS': ['$(inherited)', 'AIRMAI_ENABLE_WINE=1'],
        'OTHER_LDFLAGS[sdk=iphoneos*]': fex_link_flags + wine_link_flags,
    } if wine_runtime else {'OTHER_LDFLAGS[sdk=iphoneos*]': ['$(inherited)', '-lairmai_rppairing']}))
    test_config = config_list('test-config', {
        **common, 'PRODUCT_NAME': 'AirmaiDXRuntimeCoreTests', 'PRODUCT_BUNDLE_IDENTIFIER': 'com.airmai.runtime.tests',
        'GENERATE_INFOPLIST_FILE': 'YES', 'LD_RUNPATH_SEARCH_PATHS': ['$(inherited)', '@loader_path/Frameworks'],
        'CODE_SIGN_STYLE': 'Automatic', 'DEVELOPMENT_TEAM': os.environ.get('AIRMAIDX_DEVELOPMENT_TEAM', '')
    })

    helper_product = obj('jit-helper-product', 'PBXFileReference', explicitFileType='wrapper.app-extension',
                         path='AirmaiJITHelper.appex', sourceTree='BUILT_PRODUCTS_DIR')
    objects[products]['children'].append(helper_product)
    stik = obj('stik-framework', 'PBXFileReference', lastKnownFileType='wrapper.framework',
               path='build/local-jit-framework/StikJIT.framework', sourceTree='SOURCE_ROOT')
    objects[helper_group]['children'].append(stik)
    script = obj('local-jit-script', 'PBXFileReference', lastKnownFileType='sourcecode.javascript',
                 path='Resources/JIT/airmai-local-jit.js', sourceTree='SOURCE_ROOT')
    objects[jit_group]['children'].append(script)
    objects[uid('app-resources')]['files'].append(obj('local-jit-script-build', 'PBXBuildFile', fileRef=script))
    # A separate debug host must carry its own dynamic framework and signature.
    helper_config = config_list('jit-helper-config', {
        **common, 'PRODUCT_NAME': 'AirmaiJITHelper',
        'PRODUCT_BUNDLE_IDENTIFIER': 'com.airmai.AirmaiDX.runtime.jithelper',
        'INFOPLIST_FILE': 'Sources/JITHelper/Info.plist', 'GENERATE_INFOPLIST_FILE': 'NO',
        'CODE_SIGN_STYLE': 'Automatic', 'DEVELOPMENT_TEAM': os.environ.get('AIRMAIDX_DEVELOPMENT_TEAM', ''),
        'SKIP_INSTALL': 'YES', 'APPLICATION_EXTENSION_API_ONLY': 'YES',
        'SUPPORTED_PLATFORMS': ['iphoneos'], 'SUPPORTS_MACCATALYST': 'NO',
        'CURRENT_PROJECT_VERSION': build_number, 'MARKETING_VERSION': '0.1.0',
        'FRAMEWORK_SEARCH_PATHS': ['$(inherited)', '$(SRCROOT)/build/local-jit-framework'],
        'LD_RUNPATH_SEARCH_PATHS': ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks']
    })
    helper_phases = [
        obj('jit-helper-sources', 'PBXSourcesBuildPhase', buildActionMask=2147483647, files=helper_sources, runOnlyForDeploymentPostprocessing=0),
        obj('jit-helper-frameworks', 'PBXFrameworksBuildPhase', buildActionMask=2147483647,
            files=[obj('jit-helper-link', 'PBXBuildFile', fileRef=stik)], runOnlyForDeploymentPostprocessing=0),
        obj('jit-helper-embed', 'PBXCopyFilesBuildPhase', buildActionMask=2147483647, dstPath='', dstSubfolderSpec=10,
            files=[obj('jit-helper-framework-copy', 'PBXBuildFile', fileRef=stik,
                       settings={'ATTRIBUTES': ['CodeSignOnCopy', 'RemoveHeadersOnCopy']})], runOnlyForDeploymentPostprocessing=0)
    ]
    helper_target = obj('jit-helper-target', 'PBXNativeTarget', name='AirmaiJITHelper', productName='AirmaiJITHelper',
                        buildConfigurationList=helper_config, buildPhases=helper_phases, buildRules=[], dependencies=[],
                        productReference=helper_product, productType='com.apple.product-type.app-extension')
    helper_proxy = obj('jit-helper-proxy', 'PBXContainerItemProxy', containerPortal=project_id, proxyType=1,
                       remoteGlobalIDString=helper_target, remoteInfo='AirmaiJITHelper')
    helper_dependency = obj('jit-helper-dependency', 'PBXTargetDependency', target=helper_target, targetProxy=helper_proxy)
    app_phases.append(obj('app-embed-jit-helper', 'PBXCopyFilesBuildPhase', buildActionMask=2147483647,
                          dstPath='', dstSubfolderSpec=13, files=[obj('app-jit-helper-copy', 'PBXBuildFile',
                          fileRef=helper_product, settings={'ATTRIBUTES': ['RemoveHeadersOnCopy']})], runOnlyForDeploymentPostprocessing=0))

    app_dependencies = [app_dep, helper_dependency]
    tunnel_targets = []
    if built_in_tunnel:
        tunnel_group, tunnel_sources = files('Sources/JITTunnel', True)
        objects[root]['children'].append(tunnel_group)
        for name, kind in [('Info.plist', 'text.plist.xml'), ('NetworkExtension.entitlements', 'text.plist.entitlements')]:
            objects[tunnel_group]['children'].append(obj('tunnel-file:' + name, 'PBXFileReference',
                lastKnownFileType=kind, path=name, sourceTree='<group>'))
        objects[app_group]['children'].append(obj('app-tunnel-entitlements', 'PBXFileReference',
            lastKnownFileType='text.plist.entitlements', path='AirmaiDXTunnel.entitlements', sourceTree='<group>'))
        tunnel_product = obj('jit-tunnel-product', 'PBXFileReference', explicitFileType='wrapper.app-extension',
                             path='AirmaiJITTunnel.appex', sourceTree='BUILT_PRODUCTS_DIR')
        objects[products]['children'].append(tunnel_product)
        tunnel_config = config_list('jit-tunnel-config', {
            **common, 'PRODUCT_NAME': 'AirmaiJITTunnel',
            'PRODUCT_BUNDLE_IDENTIFIER': 'com.airmai.AirmaiDX.runtime.jittunnel',
            'INFOPLIST_FILE': 'Sources/JITTunnel/Info.plist', 'GENERATE_INFOPLIST_FILE': 'NO',
            'CODE_SIGN_ENTITLEMENTS': 'Sources/JITTunnel/NetworkExtension.entitlements',
            'CODE_SIGN_STYLE': 'Automatic', 'DEVELOPMENT_TEAM': os.environ.get('AIRMAIDX_DEVELOPMENT_TEAM', ''),
            'SKIP_INSTALL': 'YES', 'APPLICATION_EXTENSION_API_ONLY': 'YES',
            'SUPPORTED_PLATFORMS': ['iphoneos'], 'SUPPORTS_MACCATALYST': 'NO',
            'CURRENT_PROJECT_VERSION': '12', 'MARKETING_VERSION': '0.1.0',
        })
        tunnel_phases = [obj('jit-tunnel-sources', 'PBXSourcesBuildPhase', buildActionMask=2147483647,
                             files=tunnel_sources, runOnlyForDeploymentPostprocessing=0)]
        tunnel_target = obj('jit-tunnel-target', 'PBXNativeTarget', name='AirmaiJITTunnel', productName='AirmaiJITTunnel',
                            buildConfigurationList=tunnel_config, buildPhases=tunnel_phases, buildRules=[],
                            dependencies=[], productReference=tunnel_product, productType='com.apple.product-type.app-extension')
        tunnel_targets.append(tunnel_target)
        tunnel_proxy = obj('jit-tunnel-proxy', 'PBXContainerItemProxy', containerPortal=project_id, proxyType=1,
                           remoteGlobalIDString=tunnel_target, remoteInfo='AirmaiJITTunnel')
        app_dependencies.append(obj('jit-tunnel-dependency', 'PBXTargetDependency', target=tunnel_target, targetProxy=tunnel_proxy))
        objects[uid('app-embed-jit-helper')]['files'].append(obj('app-jit-tunnel-copy', 'PBXBuildFile',
            fileRef=tunnel_product, settings={'ATTRIBUTES': ['RemoveHeadersOnCopy']}))

    app_target = obj('app-target', 'PBXNativeTarget', name='AirmaiDX iOS Runtime', productName='AirmaiDX',
                     buildConfigurationList=app_config, buildPhases=app_phases, buildRules=[], dependencies=app_dependencies,
                     productReference=app_product, productType='com.apple.product-type.application')
    objects[core_target] = {'isa': 'PBXNativeTarget', 'name': 'AirmaiDXRuntimeCore', 'productName': 'AirmaiDXRuntimeCore',
                            'buildConfigurationList': core_config, 'buildPhases': core_phases, 'buildRules': [], 'dependencies': [],
                            'productReference': core_product, 'productType': 'com.apple.product-type.framework'}
    test_target = obj('test-target', 'PBXNativeTarget', name='AirmaiDXRuntimeCoreTests', productName='AirmaiDXRuntimeCoreTests',
                      buildConfigurationList=test_config, buildPhases=test_phases, buildRules=[], dependencies=[test_dep],
                      productReference=test_product, productType='com.apple.product-type.bundle.unit-test')
    objects[project_id] = {
        'isa': 'PBXProject', 'attributes': {'BuildIndependentTargetsInParallel': 'YES', 'LastUpgradeCheck': '2710'},
        'buildConfigurationList': project_config, 'compatibilityVersion': 'Xcode 14.0',
        'developmentRegion': 'en', 'knownRegions': ['zh-Hans', 'en', 'ja', 'Base'],
        'mainGroup': root, 'productRefGroup': products, 'projectDirPath': '', 'projectRoot': '',
        'targets': [app_target, core_target, test_target, helper_target] + tunnel_targets
    }

    def serialize(value, depth=0):
        if isinstance(value, dict):
            indent = '\t' * depth
            return '{\n' + ''.join('\t' * (depth + 1) + quote(k) + ' = ' + serialize(v, depth + 1) + ';\n' for k, v in value.items()) + indent + '}'
        if isinstance(value, list):
            return '(' + ', '.join(serialize(item, depth) for item in value) + (',' if value else '') + ')'
        return str(value) if isinstance(value, int) else quote(value)

    project = ROOT / project_name
    write(project / 'project.pbxproj', '// !$*UTF8*$!\n' + serialize({
        'archiveVersion': 1, 'classes': {}, 'objectVersion': 56, 'objects': objects, 'rootObject': project_id
    }) + '\n')
    workspace = project / 'project.xcworkspace/contents.xcworkspacedata'
    write(workspace, '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="self:"/></Workspace>\n')

    scheme = ET.Element('Scheme', LastUpgradeVersion='2710', version='1.3')
    action = ET.SubElement(scheme, 'BuildAction', parallelizeBuildables='YES', buildImplicitDependencies='YES')
    entries = ET.SubElement(action, 'BuildActionEntries')
    entry = ET.SubElement(entries, 'BuildActionEntry', buildForTesting='YES', buildForRunning='YES', buildForProfiling='YES', buildForArchiving='YES', buildForAnalyzing='YES')

    def reference(parent, target, name):
        ET.SubElement(parent, 'BuildableReference', BuildableIdentifier='primary', BlueprintIdentifier=target,
                      BuildableName=name, BlueprintName=objects[target]['name'], ReferencedContainer='container:' + project_name)

    reference(entry, app_target, 'AirmaiDX.app')
    test_action = ET.SubElement(scheme, 'TestAction', buildConfiguration='Debug', selectedDebuggerIdentifier='Xcode.DebuggerFoundation.Debugger.LLDB', selectedLauncherIdentifier='Xcode.IDEFoundation.Launcher.LLDB', shouldUseLaunchSchemeArgsEnv='YES')
    reference(ET.SubElement(ET.SubElement(test_action, 'Testables'), 'TestableReference', skipped='NO'), test_target, 'AirmaiDXRuntimeCoreTests.xctest')
    launch = ET.SubElement(scheme, 'LaunchAction', buildConfiguration='Debug', selectedDebuggerIdentifier='Xcode.DebuggerFoundation.Debugger.LLDB', selectedLauncherIdentifier='Xcode.IDEFoundation.Launcher.LLDB', launchStyle='0', useCustomWorkingDirectory='NO', ignoresPersistentStateOnLaunch='NO', debugDocumentVersioning='YES', allowLocationSimulation='NO')
    reference(ET.SubElement(launch, 'BuildableProductRunnable', runnableDebuggingMode='0'), app_target, 'AirmaiDX.app')
    profile = ET.SubElement(scheme, 'ProfileAction', buildConfiguration='Release', shouldUseLaunchSchemeArgsEnv='YES', savedToolIdentifier='', useCustomWorkingDirectory='NO', debugDocumentVersioning='YES')
    reference(ET.SubElement(profile, 'BuildableProductRunnable', runnableDebuggingMode='0'), app_target, 'AirmaiDX.app')
    ET.SubElement(scheme, 'AnalyzeAction', buildConfiguration='Debug')
    ET.SubElement(scheme, 'ArchiveAction', buildConfiguration='Release', revealArchiveInOrganizer='YES')
    ET.indent(scheme, space='  ')
    write(project / 'xcshareddata/xcschemes/AirmaiDX iOS Runtime.xcscheme', "<?xml version='1.0' encoding='UTF-8'?>\n" + ET.tostring(scheme, encoding='unicode'))

    probe_scheme = copy.deepcopy(scheme)
    # Xcode's LLDB process starts in / without SRCROOT in its environment.
    # Resolve the script here, rather than relying on LLDB's working directory.
    probe_import = 'command script import ' + json.dumps(str(ROOT / 'Tools/AirmaiDXJITProbe.py'), ensure_ascii=False)
    write(ROOT / 'Tools/AirmaiDXJITProbe.lldbinit',
          '# Generated by Tools/generate_xcode_project.py for this checkout.\n'
          + 'script lldb.debugger.HandleCommand(' + repr(probe_import) + ')\n')
    probe_scheme.find('LaunchAction').set('customLLDBInitFile', '$(SRCROOT)/Tools/AirmaiDXJITProbe.lldbinit')
    probe_env = ET.SubElement(probe_scheme.find('LaunchAction'), 'EnvironmentVariables')
    mode = ET.SubElement(probe_env, 'EnvironmentVariable', key='AIRMAI_PROBE_MODE', value='jit', isEnabled='YES')
    probe_scheme.find('TestAction/Testables').clear()
    ET.indent(probe_scheme, space='  ')
    write(project / 'xcshareddata/xcschemes/AirmaiDX JIT Probe.xcscheme', "<?xml version='1.0' encoding='UTF-8'?>\n" + ET.tostring(probe_scheme, encoding='unicode'))
    write(ROOT / 'Tools/AirmaiDXFEXProbe.lldbinit',
          '# Generated by Tools/generate_xcode_project.py for this checkout.\n'
          + 'script lldb.debugger.HandleCommand(' + repr(probe_import) + ')\n')
    probe_scheme.find('LaunchAction').set('customLLDBInitFile', '$(SRCROOT)/Tools/AirmaiDXFEXProbe.lldbinit')
    mode.set('value', 'fex')
    write(project / 'xcshareddata/xcschemes/AirmaiDX FEX Probe.xcscheme', "<?xml version='1.0' encoding='UTF-8'?>\n" + ET.tostring(probe_scheme, encoding='unicode'))

    # Xcode recreates LLDB-created breakpoints and drops their Python callbacks.
    # Shared Xcode breakpoint actions keep the automatic probes reproducible.
    bucket = ET.Element('Bucket', uuid='8AA20260-1108-4000-8000-000000000001', type='4', version='2.0')
    breakpoints = ET.SubElement(bucket, 'Breakpoints')
    for index, kind in enumerate(['jit', 'fex'], 1):
        proxy = ET.SubElement(breakpoints, 'BreakpointProxy', BreakpointExtensionID='Xcode.Breakpoint.SymbolicBreakpoint')
        content = ET.SubElement(proxy, 'BreakpointContent',
            uuid=f'8AA20260-1108-4000-8000-00000000000{index + 1}', shouldBeEnabled='Yes',
            ignoreCount='0', continueAfterRunningActions='No', symbolName=f'airmai_{kind}_probe_entry', moduleName='')
        actions = ET.SubElement(content, 'Actions')
        action = ET.SubElement(actions, 'BreakpointActionProxy', ActionExtensionID='Xcode.BreakpointAction.DebuggerCommand')
        ET.SubElement(action, 'ActionContent', consoleCommand='airmai-jit-launch ' + kind)
    ET.indent(bucket, space='  ')
    write(project / 'xcshareddata/xcdebugger/Breakpoints_v2.xcbkptlist', '<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(bucket, encoding='unicode'))
    print(project)


if __name__ == '__main__':
    generate()

