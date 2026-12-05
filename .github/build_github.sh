# copy lc
wget https://github.com/LiveContainer/dylibify/releases/download/1.0/dylibify
chmod +x dylibify
brew install ldid

# move lc to working folder
mv "$archive_path.xcarchive/Products/Applications" Payload

# Version stamp: four segments — the base three, plus the workflow
# run number alone as the fourth, so every nightly is
# distinguishable. Stamped here, before both zips, so the
# standalone and combined IPAs agree.
FORK_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Payload/LiveContainer.app/Info.plist).${GITHUB_RUN_NUMBER:-1}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $FORK_VERSION" Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $FORK_VERSION" Payload/LiveContainer.app/Info.plist

# temporarily move sidestore support framrwork to tmp before zip
mkdir tmp
mv Payload/LiveContainer.app/Frameworks/SideStoreSupport.framework ./tmp

zip -r "$scheme.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"

mv ./tmp/SideStoreSupport.framework Payload/LiveContainer.app/Frameworks

# put sidestore related keys into Info.plist and settings bundle
/usr/libexec/PlistBuddy -c 'Add :ALTAppGroups array' ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c 'Add :ALTAppGroups: string group.com.SideStore.SideStore' ./Payload/LiveContainer.app/Info.plist

/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1 dict" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1:CFBundleURLName string com.kdt.livecontainer.sidestoreurlscheme" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1:CFBundleURLSchemes array" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1:CFBundleURLSchemes:0 string sidestore" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2 dict" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2:CFBundleURLName string com.kdt.livecontainer.sidestorebackupurlscheme" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2:CFBundleURLSchemes array" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2:CFBundleURLSchemes:0 string sidestore-com.kdt.livecontainer" ./Payload/LiveContainer.app/Info.plist

# Only ViewAppIntent is declared here. RefreshAllIntent is deliberately
# NOT listed: its legacy SiriKit handler lives in the SideStore binary,
# which is only ever loaded into the guest (LiveProcess) process — the
# host app process has no handler to return for it, so declaring it
# would offer Shortcuts a dead intent that fails on every run. The
# supported path is the AppIntent host proxy (RefreshAllAppsIntent in
# SideStoreSupport), which needs no INIntentsSupported entry.
# (F7: handler wiring was investigated and is not possible in the host
# process without dragging the whole SideStore binary into it.)
/usr/libexec/PlistBuddy -c "Add :INIntentsSupported array" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :INIntentsSupported:0 string ViewAppIntent" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :NSUserActivityTypes array" ./Payload/LiveContainer.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :NSUserActivityTypes:0 string ViewAppIntent" ./Payload/LiveContainer.app/Info.plist

/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:Type string PSToggleSwitchSpecifier" ./Payload/LiveContainer.app/Settings.bundle/Root.plist
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:Title string Open SideStore" ./Payload/LiveContainer.app/Settings.bundle/Root.plist
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:Key string LCOpenSideStore" ./Payload/LiveContainer.app/Settings.bundle/Root.plist
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:DefaultValue bool false" ./Payload/LiveContainer.app/Settings.bundle/Root.plist

# download SideStore (nightly build of the replycore fork,
# currently from commit f64d86ae (minimuxer a04742b): keep the
# loopback endpoint across transient probe failures, reuse the
# last known good peer during derivation, and retry the readiness
# probe; Refresh All Apps returns early for guests and the guest
# launch is gated on boot).
# The nightly IPA is fetched fresh on every build; this note only
# records which SideStore the release was built against.
cd tmp
wget https://github.com/replycore/SideStore/releases/download/nightly/SideStore.ipa
unzip SideStore.ipa
cd ..

# SideStore
mv ./tmp/Payload/SideStore.app ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework
./dylibify ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore.dylib
rm ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore
mv ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore.dylib ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore
ldid -S"" ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore
cp ./.github/sidelc/LCAppInfo.plist ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/

# Strip the cellular-workflow intents (and RefreshAllIntent) from the
# bundled SideStore's own AppIntents metadata BEFORE it is copied
# anywhere: the combined app registers the same intents through its
# host proxies, and with both registrations present Shortcuts resolves
# to the framework's copies, which are not performable until SideStore
# has been opened once (LNPerformActionErrorCodeActionNotFound on a cold
# run). See .github/strip_ss_workflow_intents.py for the full story.
python3 ./.github/strip_ss_workflow_intents.py ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/Metadata.appintents/extract.actionsdata

# copy intents
cp ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/Intents.intentdefinition ./Payload/LiveContainer.app/
cp ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/ViewApp.intentdefinition ./Payload/LiveContainer.app/

# Copy the intent strings tables into the app bundle so Shortcuts
# resolves the action titles from the app bundle: the display lookup
# does not read the framework bundles' tables, so without these the
# actions fall back to their English titles even though the
# translations exist in the frameworks. AppIntents.strings covers the
# SideStore actions (incl. the renamed Refresh All Apps);
# ViewApp.strings covers Select/View App.
mkdir -p ./Payload/LiveContainer.app/zh-Hans.lproj ./Payload/LiveContainer.app/en.lproj ./Payload/LiveContainer.app/zh_CN.lproj
cp ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/zh-Hans.lproj/AppIntents.strings ./Payload/LiveContainer.app/zh-Hans.lproj/AppIntents.strings
cp ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/en.lproj/AppIntents.strings ./Payload/LiveContainer.app/en.lproj/AppIntents.strings
cp ./Payload/LiveContainer.app/Frameworks/LiveContainerSwiftUI.framework/zh-Hans.lproj/ViewApp.strings ./Payload/LiveContainer.app/zh-Hans.lproj/ViewApp.strings
cp ./Payload/LiveContainer.app/Frameworks/LiveContainerSwiftUI.framework/zh_CN.lproj/ViewApp.strings ./Payload/LiveContainer.app/zh_CN.lproj/ViewApp.strings

# AltWidgetExtension
mv ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/PlugIns/AltWidgetExtension.appex ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.kdt.livecontainer.LiveWidget"  ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable LiveWidgetExtension"  ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex/Info.plist
mv ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex/AltWidgetExtension ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex/LiveWidgetExtension

# Sign
rm -r .zsign_cache
find payloadlc/Payload -type d -name "_CodeSignature" -exec rm -r {} +

ldid -S.github/sidelc/LiveWidgetExtension_adhoc.xml ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex/LiveWidgetExtension

# SideStore translator tweak (dompling/LC-SS-widget-export, pinned
# release): shipped base64-encoded like CZFKeepAlive -- a loose dylib
# in the bundle gets its load commands rewritten by install-time
# re-signing. LC decodes, deploys and signs it at runtime, and
# LCBootstrap loads it into the bundled SideStore only. Only the
# +SideStore IPA gets it (the standalone has no SideStore).
wget https://github.com/dompling/LC-SS-widget-export/releases/download/sidestore-translator-settings-20261116-163605/SideStoreTranslator.dylib
echo "fb101c56f68be61afeb63d5591552adc9a1e721a9d8d6490199306b5990f290b  SideStoreTranslator.dylib" | shasum -a 256 -c - || exit 1
base64 -i SideStoreTranslator.dylib -o ./Payload/LiveContainer.app/SideStoreTranslator.dylib.b64
rm SideStoreTranslator.dylib

# package
zip -r "$scheme+SideStore.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"