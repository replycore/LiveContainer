import json
import plistlib
import re
import requests
import os
from datetime import datetime

def prepare_description(text):
    text = re.sub('<[^<]+?>', '', text) # Remove HTML tags
    text = re.sub(r'#{1,6}\s?', '', text) # Remove markdown header tags
    text = re.sub(r'\*{2}', '', text) # Remove all occurrences of two consecutive asterisks
    text = re.sub(r'(?<=\r|\n)-', '•', text) # Only replace - with • if it is preceded by \r or \n
    text = re.sub(r'`', '"', text) # Replace ` with "
    text = re.sub(r'\r\n\r\n', '\r \n', text) # Replace \r\n\r\n with \r \n (avoid incorrect display of the description regarding paragraphs)
    return text

def fetch_latest_release(repo_url, is_nightly: bool):
    api_url = f"https://api.github.com/repos/{repo_url}/releases"
    headers = {
        "Accept": "application/vnd.github+json",
    }
    # Authenticate when a token is available (the workflow provides
    # GITHUB_TOKEN): unauthenticated calls share the runner egress IP's
    # 60 req/h quota and intermittently fail this step with a 403,
    # which blocks the whole nightly release.
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    try:
        response = requests.get(api_url, headers=headers)
        response.raise_for_status()
        releases = response.json()
        latest_release = next((
            release for release in releases
            if (release["tag_name"] == "nightly") == is_nightly
        ), None)
        return [latest_release] if latest_release else []
    except requests.RequestException as e:
        print(f"Error fetching releases: {e}")
        raise

def get_file_size(url):
    try:
        response = requests.head(url)
        response.raise_for_status()
        return int(response.headers.get('Content-Length', 0))
    except requests.RequestException as e:
        print(f"Error getting file size: {e}")
        return 194586

def _release_version(latest_release, info_plist):
    """Version string for a release.

    Prefer the release tag: this fork's releases are four-part
    build versions (e.g. 3.8.15.97) and the tag is the version
    users see. Fall back to the three-part version in Info.plist
    when the tag is not a version (e.g. "nightly"). Using the
    Info.plist version alone would map every 3.8.15.x build to
    "3.8.15", so the source version would never advance.
    """
    tag = (latest_release or {}).get("tag_name") or ""
    if re.fullmatch(r"\d+\.\d+\.\d+(\.\d+)?", tag):
        return tag
    full_version = info_plist.get("CFBundleVersion", "")
    m = re.search(r"(\d+\.\d+\.\d+)", full_version)
    return m.group(1) if m else full_version

# Privacy usage descriptions for this fork's combined app. Every
# key maps to the same guest-permission string (copied from the
# live apps_ss_lc.json feed).
_PRIVACY_KEYS = [
    "LSRequiresIPhoneOS", "NFCReaderUsageDescription",
    "NSAppleMusicUsageDescription", "NSBluetoothAlwaysUsageDescription",
    "NSBluetoothPeripheralUsageDescription",
    "NSCalendarsFullAccessUsageDescription",
    "NSCalendarsWriteOnlyAccessUsageDescription",
    "NSCameraUsageDescription", "NSContactsUsageDescription",
    "NSFaceIDUsageDescription", "NSFallDetectionUsageDescription",
    "NSGKFriendListUsageDescription",
    "NSHealthClinicalHealthRecordsShareUsageDescription",
    "NSHealthRequiredReadAuthorizationTypeIdentifiers",
    "NSHomeKitUsageDescription", "NSIdentityUsageDescription",
    "NSLocalNetworkUsageDescription", "NSLocationDefaultAccuracyReduced",
    "NSLocationTemporaryUsageDescriptionDictionary",
    "NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription",
    "NSMicrophoneUsageDescription", "NSMotionUsageDescription",
    "NSNearbyInteractionAllowOnceUsageDescription",
    "NSNearbyInteractionUsageDescription",
    "NSPhotoLibraryAddUsageDescription", "NSPhotoLibraryUsageDescription",
    "NSRemindersFullAccessUsageDescription",
    "NSSensorKitUsageDescription", "NSSiriUsageDescription",
    "NSSpeechRecognitionUsageDescription",
    "NSUserTrackingUsageDescription", "SBAppUsesLocalNotifications",
    "UIApplicationSceneManifest", "NSHealthUpdateUsageDescription",
    "NSHealthShareUsageDescription",
    "NSLocationAlwaysAndWhenInUseUsageDescription",
]

def _fork_apps_json_template():
    """Minimal valid AltStore source for this fork's combined app
    (LiveContainer + SideStore), used when the published apps.json
    cannot be fetched (e.g. 404: it was never published to the
    1.0 release). The version fields and versions list are filled
    in by the caller once the release asset is found.
    """
    app = {
        "beta": False,
        "name": "LiveContainer + SideStore",
        "bundleIdentifier": "com.kdt.livecontainer",
        "developerName": "LiveContainer Team",
        "subtitle": "无需真正安装，就能在 LiveContainer 里运行 iOS 应用！",
        "version": "",
        "versionDate": "",
        "versionDescription": "",
        "downloadURL": "",
        "localizedDescription": "LiveContainer 与 SideStore 的二合一版本：无需真正安装，就能在 LiveContainer 里运行 iOS 应用。内置 SideStore，可直接续签和管理应用，支持蜂窝数据刷新。无需越狱，无需电脑。",
        "iconURL": "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/AppIcon1024.png",
        "tintColor": "#0784FC",
        "category": "utilities",
        "size": 0,
        "screenshotURLs": [
            "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/combo-1.jpg",
            "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/combo-2.jpg",
            "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/combo-3.jpg",
        ],
        "appPermissions": {
            "entitlements": [
                "application-identifier",
                "com.apple.security.application-groups",
                "get-task-allow", "keychain-access-groups",
                "com.apple.developer.kernel.extended-virtual-addressing",
                "com.apple.developer.kernel.increased-memory-limit",
                "com.apple.developer.healthkit.background-delivery",
                "com.apple.developer.healthkit",
                "com.apple.developer.healthkit.access",
            ],
            "privacy": {
                k: "The guest app is requesting for this permission."
                for k in _PRIVACY_KEYS
            },
        },
        "versions": [],
    }
    return {
        "name": "LiveContainer + SideStore",
        "identifier": "com.livecontainer.source",
        "website": "https://github.com/replycore/LiveContainer",
        "subtitle": "replycore 的二合一自更新源，只提供 LiveContainer + SideStore 的更新。",
        "description": "这是 replycore 的 LiveContainer + SideStore 二合一专用源，只提供这一个应用的更新。\n\n无需真正安装，就能在 LiveContainer 里运行 iOS 应用！",
        "tintColor": "#0784FC",
        "iconURL": "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/AppIcon1024.png",
        "headerURL": "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/header.png",
        "apps": [app],
        "news": [],
    }

def update_json_file_release(repo_url, json_file, latest_release):
    if isinstance(latest_release, list) and latest_release:
        latest_release = latest_release[0]
    else:
        print("Error getting latest release")
        return

    try:
        apps_json_url = f"https://github.com/{repo_url}/releases/download/1.0/apps.json"
        response = requests.get(apps_json_url)
        if response.status_code == 404:
            # apps.json was never published to the 1.0 release: start
            # from the fork's template instead of crashing.
            print("apps.json not found in Release 1.0; starting from template.")
            data = _fork_apps_json_template()
        else:
            response.raise_for_status()
            data = response.json()
    except json.JSONDecodeError as e:
        print(f"Error reading JSON file: {e}")
        data = {"apps": []}
        raise

    app = data["apps"][0]

    with open("LiveContainer/Info.plist", 'rb') as infile:
        info_plist = plistlib.load(infile)
    # This fork's product is the combined LiveContainer+SideStore
    # IPA, and its releases are four-part build versions: the
    # release tag is the version (see _release_version).
    version = _release_version(latest_release, info_plist)

    tag = latest_release["tag_name"]
    version_date = latest_release["published_at"]
    date_obj = datetime.strptime(version_date, "%Y-%m-%dT%H:%M:%SZ")

    description = latest_release["body"]
    description = prepare_description(description)

    assets = latest_release.get("assets", [])
    download_url = None
    size = None
    for asset in assets:
        if asset["name"] == f"LiveContainer+SideStore.ipa":
            download_url = asset["browser_download_url"]
            size = asset["size"]
            break

    if download_url is None or size is None:
        print("Error: IPA file not found in release assets.")
        return

    version_entry = {
        "version": version,
        "date": version_date,
        "localizedDescription": description,
        "downloadURL": download_url,
        "size": size
    }

    duplicate_entries = [item for item in app["versions"] if item["version"] == version]
    if duplicate_entries:
        app["versions"].remove(duplicate_entries[0])

    app["versions"].insert(0, version_entry)

    app.update({
        "version": version,
        "versionDate": version_date,
        "versionDescription": description,
        "downloadURL": download_url,
        "size": size
    })

    if "news" not in data:
        data["news"] = []

    news_identifier = f"release-{version}"
    date_string = date_obj.strftime("%d/%m/%y")
    news_entry = {
        "appID": "com.kdt.livecontainer",
        "caption": f"Update of LiveContainer just got released!",
        "date": latest_release["published_at"],
        "identifier": news_identifier,
        "imageURL": "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/release.png",
        "notify": True,
        "tintColor": "#0784FC",
        "title": f"{version} - LiveContainer  {date_string}",
        "url": f"https://github.com/replycore/LiveContainer/releases/tag/{tag}"
    }

    news_entry_exists = any(item["identifier"] == news_identifier for item in data["news"])
    if not news_entry_exists:
        data["news"].append(news_entry)

    try:
        with open(json_file, "w") as file:
            json.dump(data, file, indent=2, ensure_ascii=False)
        print("JSON file updated successfully.")
    except IOError as e:
        print(f"Error writing to JSON file: {e}")
        raise

def update_json_file_nightly(json_file, nightly_release):
    if isinstance(nightly_release, list) and nightly_release:
        nightly_release = next((item for item in nightly_release if item["tag_name"] == "nightly"), None)
    else:
        print("Error getting nightly release")
        return

    try:
        with open(json_file, "r") as file:
            data = json.load(file)
    except json.JSONDecodeError as e:
        print(f"Error reading JSON file: {e}")
        data = {"apps": []}
        raise

    app = data["apps"][0]

    with open("LiveContainer/Info.plist", 'rb') as infile:
        info_plist = plistlib.load(infile)
    full_version = info_plist["CFBundleVersion"]
    tag = nightly_release["tag_name"]
    version = re.search(r"(\d+\.\d+\.\d+)", full_version).group(1)
    version_date = nightly_release["published_at"]
    date_obj = datetime.strptime(version_date, "%Y-%m-%dT%H:%M:%SZ")

    nightly_link = os.environ.get("NIGHTLY_LINK", "")
    commit_sha = os.environ.get("commit_sha", "")[:7]
    commit_msg = os.environ.get("commit_msg", "").strip()

    description = f"""\
Nightly build from [{commit_sha}](https://github.com/LiveContainer/LiveContainer/commit/{commit_sha}):\
 {commit_msg}

This is a nightly release [created automatically with GitHub Actions workflow]({nightly_link}).
"""
    description = prepare_description(description)

    assets = nightly_release.get("assets", [])
    download_url = None
    for asset in assets:
        if asset["name"] == f"LiveContainer.ipa":
            download_url = asset["browser_download_url"]
            break

    if download_url is None:
        print("Error: IPA file not found in release assets.")
        return

    # The size must come from the just-built local package, not from
    # the release object: this step runs BEFORE the new IPA is
    # uploaded, so the release the API returns is still the previous
    # build and its asset size is the old package's size (one version
    # behind). The local LiveContainer.ipa is the new package this
    # run will upload (downloaded by the "Download a Build Artifact"
    # step above), so its size is always correct.
    try:
        size = os.path.getsize("LiveContainer.ipa")
    except OSError as e:
        print(f"Error getting local IPA size: {e}")
        return

    version_entry = {
        "version": version,
        "date": version_date,
        "localizedDescription": description,
        "downloadURL": download_url,
        "size": size,
        "commit": commit_sha,
        "headline": commit_msg
    }

    app["versions"].clear()
    app["versions"].append(version_entry)

    app.update({
        "version": version,
        "versionDate": version_date,
        "versionDescription": description,
        "downloadURL": download_url,
        "size": size,
        "commit": commit_sha,
        "headline": commit_msg
    })

    data["news"] = []

    try:
        with open(json_file, "w") as file:
            json.dump(data, file, indent=2)
        print("JSON file updated successfully.")
    except IOError as e:
        print(f"Error writing to JSON file: {e}")
        raise

def update_json_file_release_ss_lc(repo_url, json_file, latest_release, is_nightly: bool):
    if isinstance(latest_release, list) and latest_release:
        latest_release = latest_release[0]
    else:
        print("Error getting latest release")
        return

    try:
        apps_json_url = f"https://github.com/{repo_url}/releases/download/1.0/apps_ss_lc.json"
        response = requests.get(apps_json_url)
        response.raise_for_status()
        data = response.json()
    except json.JSONDecodeError as e:
        print(f"Error reading JSON file: {e}")
        data = {"apps": []}
        raise

    app = data["apps"][0]

    with open("LiveContainer/Info.plist", 'rb') as infile:
        info_plist = plistlib.load(infile)
    # Same tag-first version as update_json_file_release: the
    # release tag is the version (see _release_version).
    version = _release_version(latest_release, info_plist)

    tag = latest_release["tag_name"]
    version_date = latest_release["published_at"]
    date_obj = datetime.strptime(version_date, "%Y-%m-%dT%H:%M:%SZ")

    commit_sha = os.environ.get("commit_sha", "")[:7]
    commit_msg = os.environ.get("commit_msg", "").strip()

    description = f"""\
Nightly build from [{commit_sha}](https://github.com/LiveContainer/LiveContainer/commit/{commit_sha}):\
 {commit_msg}
    """
    assets = latest_release.get("assets", [])
    download_url = None
    size = None
    for asset in assets:
        if asset["name"] == f"LiveContainer+SideStore.ipa":
            download_url = asset["browser_download_url"]
            size = asset["size"]
            break

    if download_url is None or size is None:
        print("Error: IPA file not found in release assets.")
        return

    version_entry = {
        "version": version,
        "date": version_date,
        "localizedDescription": description,
        "downloadURL": download_url,
        "size": size
    }

    if not is_nightly:
        # Idempotency: if the stable channel already offers this
        # exact release, there is nothing to change. Write the
        # fetched feed back unchanged so the 1.0 release's
        # apps_ss_lc.json stays byte-identical (and the nightly
        # entry is never mixed into the stable channel).
        stable_channel = next(
            (c for c in app.get("releaseChannels", [])
             if c.get("track") == "stable"), None)
        stable_first = (
            (stable_channel or {}).get("releases") or [None])[0]
        if (stable_first
                and stable_first.get("version") == version
                and stable_first.get("downloadURL") == download_url
                and stable_first.get("size") == size):
            with open(json_file, "w") as file:
                json.dump(data, file, indent=2, ensure_ascii=False)
            print("apps_ss_lc.json already up to date; unchanged.")
            return

        duplicate_entries = [item for item in app["versions"] if item["version"] == version]
        if duplicate_entries:
            app["versions"].remove(duplicate_entries[0])

        app["versions"].insert(0, version_entry)

        app.update({
            "version": version,
            "versionDate": version_date,
            "versionDescription": description,
            "downloadURL": download_url,
            "size": size
        })
        # The stable channel holds stable releases only: the new
        # entry plus the previously recorded stable ones. Never
        # the whole versions list, which also carries the nightly
        # entry.
        channels = app['releaseChannels']
        for channel in channels:
            if channel['track'] != 'stable':
                continue
            previous_stable = [
                r for r in (channel.get("releases") or [])
                if r.get("version") != version
                and "/nightly/" not in (r.get("downloadURL") or "")
            ]
            channel['releases'] = [version_entry] + previous_stable


        if "news" not in data:
            data["news"] = []

        news_identifier = f"release-{version}"
        date_string = date_obj.strftime("%d/%m/%y")
        news_entry = {
            "appID": "com.kdt.livecontainer",
            "caption": f"Update of LiveContainer just got released!",
            "date": latest_release["published_at"],
            "identifier": news_identifier,
            "imageURL": "https://raw.githubusercontent.com/replycore/LiveContainer/main/screenshots/release.png",
            "notify": True,
            "tintColor": "#0784FC",
            "title": f"{version} - LiveContainer  {date_string}",
            "url": f"https://github.com/replycore/LiveContainer/releases/tag/{tag}"
        }

        news_entry_exists = any(item["identifier"] == news_identifier for item in data["news"])
        if not news_entry_exists:
            data["news"].append(news_entry)
    else:
        channels = app['releaseChannels']
        for channel in channels:
            if channel['track'] != 'nightly':
                continue
            channel['releases'] = [version_entry]
    try:
        with open(json_file, "w") as file:
            json.dump(data, file, indent=2, ensure_ascii=False)
        print("JSON file updated successfully.")
    except IOError as e:
        print(f"Error writing to JSON file: {e}")
        raise


def _is_real_stable_release(entry):
    """Whether a stable-channel release entry is a genuine promotion.

    A real promotion points at a permanent per-version release
    asset in this repository, with a real version number. Anything
    else is a leftover and must not be carried over: a 0.0.0
    placeholder, the broken 3.8.14.319 entry (its download URL
    404s, and 319 would be offered as a "newer" version), or an
    entry pointing at the rolling nightly asset / outside this
    repository's releases (the nightly asset is overwritten by
    the next build, so it is not a stable release).
    """
    version = entry.get("version") or ""
    url = entry.get("downloadURL") or ""
    if version in ("0.0.0", "3.8.14.319"):
        return False
    if not url.startswith(
        "https://github.com/replycore/LiveContainer/releases/download/"
    ):
        return False
    if "/releases/download/nightly/" in url:
        return False
    return True


def preserved_channels(previous_app, template_app):
    """Pick the non-nightly channels that survive a regeneration.

    The previously published feed is the live truth and wins; the
    committed template is the fallback (first channeled build, or
    the previous feed could not be read). The stable track is
    carried over only when it holds a real promoted release
    (see _is_real_stable_release); broken or placeholder stable
    entries are dropped rather than offered as updates.
    """
    picked = {}
    for source in (previous_app, template_app):
        if not source:
            continue
        for channel in source.get("releaseChannels", []):
            track = channel.get("track")
            if not track or track == "nightly" or track in picked:
                continue
            releases = channel.get("releases") or []
            if not releases:
                continue
            if track == "stable" and not _is_real_stable_release(releases[0]):
                continue
            picked[track] = channel
    ordered = [picked[t] for t in ("stable", "alpha") if t in picked]
    ordered.extend(
        channel
        for track, channel in picked.items()
        if track not in ("stable", "alpha")
    )
    return ordered


def regenerate_ss_lc_feed(repo_url, nightly_release):
    # Ann's fork: the apps_ss_lc feed is the bundled SideStore's
    # built-in source, and it must describe HER latest combined
    # build. Rebuild it from the committed template
    # (.github/apps_ss_lc.json) plus the just-published nightly
    # release's LiveContainer+SideStore.ipa asset. Runs after the
    # nightly release step (SS_LC_ONLY=1), so the release it reads
    # is the current build, not the previous one. The version is
    # the full four-part build version, matching what
    # build_github.sh stamps into the IPA
    # (CFBundleShortVersionString + "." + GITHUB_RUN_NUMBER).
    if isinstance(nightly_release, list) and nightly_release:
        nightly_release = nightly_release[0]
    else:
        print("Error getting nightly release")
        return

    json_file = "./.github/apps_ss_lc.json"
    with open(json_file, "r") as file:
        data = json.load(file)

    app = data["apps"][0]

    with open("LiveContainer/Info.plist", 'rb') as infile:
        info_plist = plistlib.load(infile)
    base_version = info_plist["CFBundleShortVersionString"]
    run_number = os.environ.get("GITHUB_RUN_NUMBER")
    version = f"{base_version}.{run_number}" if run_number else base_version

    assets = nightly_release.get("assets", [])
    download_url = None
    size = None
    for asset in assets:
        if asset["name"] == "LiveContainer+SideStore.ipa":
            download_url = asset["browser_download_url"]
            size = asset["size"]
            break

    if download_url is None or size is None:
        print("Error: LiveContainer+SideStore.ipa not found in release assets.")
        return

    commit_sha = os.environ.get("commit_sha", "")[:7]
    commit_msg = os.environ.get("commit_msg", "").strip()
    if commit_sha:
        description = f"构建自提交 [{commit_sha}](https://github.com/{repo_url}/commit/{commit_sha})：{commit_msg}"
    else:
        description = "Nightly 构建。"

    version_entry = {
        "version": version,
        "date": nightly_release["published_at"],
        "localizedDescription": description,
        "downloadURL": download_url,
        "size": size
    }

    # Top-level version / versions / downloadURL / size stay
    # nightly on purpose: the in-app updater picks a release from
    # releaseChannels (stable by default, nightly when beta
    # updates are on) and only falls back to these fields when no
    # channel has releases, so they keep describing the latest
    # build overall.
    app["versions"] = [version_entry]
    app.update({
        "version": version,
        "versionDate": nightly_release["published_at"],
        "versionDescription": description,
        "downloadURL": download_url,
        "size": size
    })
    # Only the nightly channel describes this build. The stable /
    # alpha channels change solely on an explicit promotion, so
    # carry them over from the currently published feed (fetched
    # from Release 1.0, where the feed lives); the committed
    # template is the fallback if that fetch fails.
    previous_app = None
    try:
        headers = {"Accept": "application/vnd.github+json"}
        token = os.environ.get("GITHUB_TOKEN")
        if token:
            headers["Authorization"] = f"Bearer {token}"
        response = requests.get(
            f"https://github.com/{repo_url}/releases/download/1.0/apps_ss_lc.json",
            headers=headers,
            timeout=30,
        )
        response.raise_for_status()
        previous_app = response.json()["apps"][0]
    except Exception as e:
        print(f"Previous combo feed unavailable ({e}); using template channels.")
    nightly_channel = {"track": "nightly", "releases": [dict(version_entry)]}
    app["releaseChannels"] = [nightly_channel] + preserved_channels(
        previous_app, app
    )

    data["news"] = []

    with open(json_file, "w") as file:
        json.dump(data, file, indent=2, ensure_ascii=False)
    print("apps_ss_lc.json regenerated for", version)


def main():
    # The repo this workflow runs in is this repository:
    # the old hardcoded value made builds mirror another
    # repository's releases and feed instead of this one's.
    repo_url = os.environ.get("GITHUB_REPOSITORY", "LiveContainer/LiveContainer")
    is_nightly = "NIGHTLY_LINK" in os.environ

    try:
        if os.environ.get("SS_LC_ONLY"):
            fetched_data_latest = fetch_latest_release(repo_url, True)
            regenerate_ss_lc_feed(repo_url, fetched_data_latest)
            return

        fetched_data_latest = fetch_latest_release(repo_url, is_nightly)
        if is_nightly:
            json_file = "./.github/apps_nightly.json"
            update_json_file_nightly(json_file, fetched_data_latest)
            # apps_ss_lc.json is intentionally NOT touched here:
            # it is regenerated after the nightly release step
            # (SS_LC_ONLY=1) so it describes the current build.
        else:
            json_file = "./.github/apps.json"
            update_json_file_release(repo_url, json_file, fetched_data_latest)
            update_json_file_release_ss_lc(repo_url, "./.github/apps_ss_lc.json", fetched_data_latest, False)
    except Exception as e:
        print(f"An error occurred: {e}")
        raise

if __name__ == "__main__":
    main()
