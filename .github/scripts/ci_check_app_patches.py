import os
import json
import zipfile
import hashlib
import re
import fnmatch
import subprocess
import glob
import urllib.request
import sys as _sys
try:
    import tomllib
except ModuleNotFoundError:  # pragma: no cover - CI runs Python >= 3.11
    tomllib = None
_sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# Sibling modules, importable only because of the insert above - keep them after
# it. isort:skip stops the formatter lifting them back over the path setup.
import jsonfmt  # isort:skip  # noqa: E402
from patchers import (  # isort:skip  # noqa: E402
    bundle_globs_for_cli_sources,
    ci_bundle_diffable,
)

# Every bundle extension rvb knows how to download. Cleanup uses the union so a
# stale asset from a different patcher kind cannot survive into the next repo.
_BUNDLE_ASSET_GLOBS = ('*.mpp', '*.rvp', '*.jar', '*.reseam')


def load_channel_config(channel):
    filename = f"config.{channel}.json"
    if not os.path.exists(filename):
        subprocess.run(
            ["bash", ".github/scripts/ci_compile_base_configs.sh"], check=False)
    if os.path.exists(filename):
        try:
            with open(filename, 'r', encoding='utf-8') as f:
                return json.load(f)
        except Exception as e:
            print(f"Warning: Failed to read {filename}: {e}")
    return {}


def get_app_mappings():
    apps_stable = {}
    apps_beta = {}
    cli_sources = {}

    for channel, target_dict in [('stable', apps_stable), ('beta', apps_beta)]:
        data = load_channel_config(channel)
        for key, val in data.items():
            if not isinstance(val, dict):
                continue

            enabled = val.get('enabled', True)
            if isinstance(enabled, str):
                enabled = enabled.lower() == 'true'
            if not enabled:
                continue

            src = (val.get('patches-source')
                   or 'morpheapp/morphe-patches').strip().lower()
            cli_src = (val.get('cli-source')
                       or 'morpheapp/morphe-desktop').strip().lower()
            if cli_src:
                cli_sources.setdefault(src, set()).add(cli_src)

            pkg_name = val.get('pkg-name') or ''
            app_name = (val.get('app-name') or '').lower()
            patch_folder = (val.get('patch-folder') or '').lower()

            if not pkg_name:
                m_git = val.get('github-dlurl') or ''
                m_arch = val.get('archive-dlurl') or ''
                if 'releases/tag/' in m_git:
                    pkg_name = m_git.rstrip('/').split('/')[-1]
                elif 'apks/' in m_arch:
                    pkg_name = m_arch.rstrip('/').split('/')[-1]

            if pkg_name:
                target_dict.setdefault(src, {})[key] = {
                    'pkg': pkg_name,
                    'app_name': app_name,
                    'patch_folder': patch_folder
                }

    return apps_stable, apps_beta, cli_sources


def process_zip(path, pkg_info):
    pkgs = list(pkg_info.keys())
    pkg_bytes = {p: p.encode() for p in pkgs}
    buckets = {p: hashlib.md5() for p in pkgs + ['shared']}
    comp_map = {}
    all_comps = set()

    with zipfile.ZipFile(path) as z:
        # Pass 1: Build all_comps
        for info in z.infolist():
            m = re.search(
                r'(?:^|/)(?:patches|patched_up)/([^/]+)/', info.filename)
            if m:
                comp = m.group(1)
                if comp not in ['shared', 'all']:
                    all_comps.add(comp)

        # Inject explicitly defined patch-folders from config so they are evaluated even if the regex above missed them
        for meta in pkg_info.values():
            pf_str = meta.get('patch_folder', '')
            if pf_str:
                for pf in pf_str.split():
                    if pf != '*':
                        all_comps.add(pf)

        # Pass 2: Heuristics
        for comp in all_comps:
            for pkg, meta in pkg_info.items():
                pf_str = meta.get('patch_folder', '')
                an = meta.get('app_name', '')
                an_clean = an.replace('-', '')

                if pf_str:
                    pfs = pf_str.split()
                    if '*' in pfs:
                        pass  # Handled by global catch-all
                    elif comp in pfs:
                        comp_map.setdefault(comp, set()).add(pkg)
                    continue

                if an and (comp == an or comp == an_clean):
                    comp_map.setdefault(comp, set()).add(pkg)
                elif pkg and comp in pkg.split('.'):
                    # Prevent youtube from mapping to youtube-music
                    if comp == 'youtube' and 'music' in an.lower():
                        continue
                    comp_map.setdefault(comp, set()).add(pkg)

        # Pass 3: Bytecode Fallback
        for info in z.infolist():
            if info.filename.endswith('.class'):
                content = z.read(info)
                for pkg, b_pkg in pkg_bytes.items():
                    pf = pkg_info[pkg].get('patch_folder', '')
                    if pf:
                        continue  # Explicitly defined patch-folders shouldn't use bytecode fallback

                    if b_pkg in content:
                        m = re.search(
                            r'(?:^|/)(?:patches|patched_up)/([^/]+)/', info.filename)
                        if m:
                            comp = m.group(1)
                            if comp not in ['shared', 'all']:
                                comp_map.setdefault(comp, set()).add(pkg)

        sorted_comps = sorted(list(all_comps), key=len, reverse=True)
        comp_regexes = {comp: re.compile(
            r'(^|/|-|_)' + re.escape(comp) + r'(/|\.|-|_)') for comp in sorted_comps}

        for info in sorted(z.infolist(), key=lambda x: x.filename):
            if info.is_dir():
                continue
            if info.filename.startswith('META-INF/') or info.filename == 'classes.dex':
                continue

            content = z.read(info)

            # Wildcard catch-all: if an app uses '*', hash EVERYTHING for it
            for pkg in pkgs:
                pf_str = pkg_info[pkg].get('patch_folder', '')
                if pf_str and '*' in pf_str.split():
                    buckets[pkg].update(content)

            assigned = False
            # 1. Directory Structure matching (Primary source of truth)
            for comp, reg in comp_regexes.items():
                if reg.search(info.filename):
                    if comp in comp_map:
                        for p in comp_map[comp]:
                            buckets[p].update(content)
                    assigned = True  # Mark as handled to avoid shared bucket poisoning
                    break

            # 2. Bytecode Fallback (For isolated patches or shared/ folders)
            if not assigned:
                for pkg, b_pkg in pkg_bytes.items():
                    if b_pkg in content:
                        buckets[pkg].update(content)
                        assigned = True

            if not assigned:
                buckets['shared'].update(content)
    return {k: v.hexdigest() for k, v in buckets.items()}


def process_reseam_zip(path, pkg_info):
    """Hash a Reseam bundle by each configured app's patch fingerprint set.

    `.reseam` is a ZIP with a TOML manifest. Reseam records a fingerprint for
    each patch based on its module and dependency modules. For an app, start
    from patches compatible with its package plus universal patches, follow
    their local dependencies, and hash those records. Universal patches are
    included in every app conservatively because config may opt one in; patch
    modules for packages absent from this config are ignored. This mirrors the
    bundle's per-app update model and avoids hashing the complete YouTube/Music
    jars into every app's bucket. Unrecognized manifest shapes raise so the
    caller safely queues every app rather than silently missing a patch update.
    """
    if tomllib is None:
        raise RuntimeError("Python 3.11+ is required to parse Reseam bundle manifests")

    with zipfile.ZipFile(path) as archive:
        manifest = tomllib.loads(archive.read('manifest.toml').decode('utf-8'))

    bundle_name = (manifest.get('bundle') or {}).get('name')
    patches = manifest.get('patches')
    fingerprints = manifest.get('fingerprints')
    if not bundle_name or not isinstance(patches, list) or not isinstance(fingerprints, dict):
        raise ValueError("Reseam manifest is missing bundle name, patches, or fingerprints")

    by_id = {}
    for patch in patches:
        if not isinstance(patch, dict):
            raise ValueError("Reseam manifest contains a malformed patch record")
        patch_id = patch.get('id')
        if not isinstance(patch_id, str) or not patch_id:
            raise ValueError("Reseam manifest contains a patch without an id")
        if patch_id in by_id:
            raise ValueError(f"Reseam manifest contains duplicate patch id: {patch_id}")
        fingerprint = fingerprints.get(patch_id)
        if not isinstance(fingerprint, str) or not re.fullmatch(r'[0-9a-fA-F]{64}', fingerprint):
            raise ValueError(f"Reseam manifest has no valid fingerprint for patch: {patch_id}")
        by_id[patch_id] = patch

    def local_dependency_id(reference):
        if not isinstance(reference, str) or not reference:
            raise ValueError("Reseam patch has a malformed dependency")
        if '/' in reference:
            dep_bundle, dep_id = reference.split('/', 1)
            if dep_bundle != bundle_name:
                raise ValueError(
                    f"Patch depends on external bundle {dep_bundle}; cannot safely diff it independently")
            return dep_id
        return reference

    def patch_record(patch_id):
        patch = by_id[patch_id]
        # Keep the display name because CLI selection can use names as well as
        # IDs; a rename can invalidate an existing config. Exclude descriptions
        # and translations, which do not change patch execution or selection.
        fields = {
            'bundle': patch.get('bundle'),
            'id': patch_id,
            'name': patch.get('name'),
            'fingerprint': fingerprints[patch_id],
            'compatibility': patch.get('compatibility'),
            'dependencies': patch.get('dependencies'),
            'options': patch.get('options'),
            'presets': patch.get('presets'),
            'enabled_by_default': patch.get('enabled_by_default'),
            'hidden': patch.get('hidden'),
            'rewrites_output': patch.get('rewrites_output'),
            'incompatibility': patch.get('incompatibility'),
        }
        return json.dumps(
            fields, sort_keys=True, separators=(',', ':'), ensure_ascii=False,
        ).encode('utf-8')

    package_by_scope = {
        'youtube': 'com.google.android.youtube',
        'music': 'com.google.android.apps.youtube.music',
    }

    def universal_applies(patch_id, package):
        # Compatibility is universal, but the patch's declaration module still
        # says which app it changes. Preserve cross-app/shared and all-app
        # modules; unknown layouts are included conservatively for every app.
        parts = patch_id.split('.')
        if len(parts) >= 5 and parts[:3] == ['app', 'morphe', 'patches']:
            scope = parts[3]
            owner = package_by_scope.get(scope)
            if owner:
                return owner == package
        return True

    app_records = {}
    for package in pkg_info:
        roots = set()
        for patch_id, patch in by_id.items():
            compatibility = patch.get('compatibility') or {}
            kind = compatibility.get('kind')
            if kind == 'universal':
                # Universal patches in app-specific modules only affect that
                # app; shared/all and unknown module layouts stay conservative.
                if universal_applies(patch_id, package):
                    roots.add(patch_id)
            elif kind == 'packages':
                packages = compatibility.get('packages')
                if not isinstance(packages, list):
                    raise ValueError(f"Malformed package compatibility for patch: {patch_id}")
                if any(item.get('package') == package for item in packages
                       if isinstance(item, dict)):
                    roots.add(patch_id)
            else:
                raise ValueError(f"Unknown Reseam compatibility kind for patch {patch_id}: {kind}")

        included = set()
        pending = list(roots)
        while pending:
            patch_id = pending.pop()
            if patch_id in included:
                continue
            patch = by_id.get(patch_id)
            if patch is None:
                raise ValueError(f"Reseam dependency references unknown local patch: {patch_id}")
            included.add(patch_id)
            dependencies = patch.get('dependencies') or []
            if not isinstance(dependencies, list):
                raise ValueError(f"Malformed dependencies for Reseam patch: {patch_id}")
            for reference in dependencies:
                dependency = local_dependency_id(reference)
                if dependency is not None:
                    pending.append(dependency)

        app_records[package] = included

    # The manifest doesn't expose module IDs separately from patch fingerprints.
    # Hash the applicable patch records per app and keep a constant shared marker;
    # if the schema is ever too ambiguous to classify, fail above and use the
    # conservative trigger-all path.
    bundle = manifest.get('bundle') or {}
    shared = hashlib.md5()
    shared.update(b'reseam-shared-v1\n')
    shared.update(f"name={bundle_name}\n".encode('utf-8'))
    shared.update(f"format={bundle.get('format_version')}\n".encode('utf-8'))
    shared.update(f"engine={bundle.get('engine')}\n".encode('utf-8'))

    result = {'shared': shared.hexdigest()}
    for package, included in app_records.items():
        digest = hashlib.md5()
        for patch_id in sorted(included):
            digest.update(patch_record(patch_id))
            digest.update(b'\n')
        result[package] = digest.hexdigest()

    return result


def cleanup_bundle_assets():
    for pattern in _BUNDLE_ASSET_GLOBS:
        for path in glob.glob(pattern):
            os.remove(path)


def evaluate_repo_channel(repo_lower, repo, tag, channel, new_info, hashes, active_list, apps_stable, apps_beta, is_diffable, cli_sources):
    repo_apps = apps_stable.get(
        repo_lower, {}) if channel == 'stable' else apps_beta.get(repo_lower, {})
    print(f"::group::{repo} [{channel}] @ {tag}")
    if not repo_apps:
        print(f"  No enabled apps found. Skipping patch inspection.")
        print("::endgroup::")
        return

    pkg_info = {}
    for meta in repo_apps.values():
        pkg = meta['pkg']
        if pkg not in pkg_info:
            pkg_info[pkg] = meta

    if not is_diffable:
        print(
            f"  No supported per-app bundle hasher for {', '.join(sorted(cli_sources)) or 'unknown CLI'} — triggering all {len(repo_apps)} app(s).")
        print(
            f"::notice title=Patch Update [{channel}]::{repo} — no supported per-app bundle hasher, triggering all {len(repo_apps)} app(s)")
        active_list.extend(repo_apps.keys())
        print("::endgroup::")
        return

    asset_globs = bundle_globs_for_cli_sources(cli_sources)
    cleanup_bundle_assets()

    try:
        host = new_info.get('host', 'github')
        if host == 'gitlab':
            encoded_repo = repo.replace('/', '%2F')
            api_url = f"https://gitlab.com/api/v4/projects/{encoded_repo}/releases/{tag}"
            req = urllib.request.Request(api_url)
            with urllib.request.urlopen(req) as response:
                release_data = json.loads(response.read().decode('utf-8'))

            download_url = None
            file_name = None
            for link in release_data.get('assets', {}).get('links', []):
                name = link.get('name', '')
                if any(fnmatch.fnmatch(name.lower(), pattern.lower())
                       for pattern in asset_globs):
                    download_url = link.get(
                        'direct_asset_url') or link.get('url')
                    file_name = name
                    break

            if not download_url:
                raise Exception(
                    f"No bundle asset ({', '.join(asset_globs)}) found in GitLab release for {repo}@{tag}")

            dl_req = urllib.request.Request(
                download_url, headers={'Accept': 'application/octet-stream'})
            with urllib.request.urlopen(dl_req) as dl_resp, open(file_name, 'wb') as out_file:
                out_file.write(dl_resp.read())
        elif host == 'codeberg' or host.startswith(('http://', 'https://')):
            # Forgejo/Gitea (codeberg.org or an opt-in instance URL): the tag
            # endpoint is GitHub-shaped, but the asset link lives in
            # browser_download_url (.url comes back null) and `gh` cannot address
            # a non-GitHub forge at all. An instance URL is the host value itself.
            base = 'https://codeberg.org' if host == 'codeberg' else host.rstrip('/')
            api_url = f"{base}/api/v1/repos/{repo}/releases/tags/{tag}"
            req = urllib.request.Request(
                api_url, headers={'Accept': 'application/json', 'User-Agent': 'Mozilla/5.0 (rvb-patch-sync)'})
            with urllib.request.urlopen(req, timeout=45) as response:
                release_data = json.loads(response.read().decode('utf-8'))

            download_url = None
            file_name = None
            for asset in (release_data.get('assets') or []):
                name = asset.get('name', '')
                if any(fnmatch.fnmatch(name.lower(), pattern.lower())
                       for pattern in asset_globs):
                    download_url = asset.get(
                        'browser_download_url') or asset.get('url')
                    file_name = name
                    break

            if not download_url:
                raise Exception(
                    f"No bundle asset ({', '.join(asset_globs)}) found in Forgejo release for {repo}@{tag}")

            dl_req = urllib.request.Request(
                download_url, headers={'User-Agent': 'Mozilla/5.0 (rvb-patch-sync)'})
            with urllib.request.urlopen(dl_req, timeout=45) as dl_resp, open(file_name, 'wb') as out_file:
                out_file.write(dl_resp.read())
        else:
            # Download asset using gh cli
            command = ['gh', 'release', 'download', tag, '-R', repo]
            for pattern in asset_globs:
                command.extend(['-p', pattern])
            command.append('--clobber')
            subprocess.run(command, check=True, capture_output=True)

        # Find downloaded files
        files = []
        for pattern in asset_globs:
            files.extend(glob.glob(pattern))
        files = sorted(set(files))
        # Exclude CLI jars; do not apply that filename heuristic to native
        # bundle assets such as `.reseam`.
        files = [f for f in files
                 if not (f.lower().endswith('.jar') and 'cli' in f.lower())]

        if len(files) > 1:
            no_dev_files = [f for f in files if '-dev' not in f.lower()]
            if len(no_dev_files) == 1:
                files = no_dev_files

        if len(files) > 1:
            no_debug_files = [f for f in files if 'debug' not in f.lower()]
            if len(no_debug_files) >= 1:
                files = no_debug_files

        if len(files) > 1:
            version = tag[1:] if tag.startswith('v') else tag
            version_files = [f for f in files if version in f]
            if len(version_files) >= 1:
                files = version_files

        if not files:
            print(
                f"  ::warning::No patch file found. Defaulting to trigger all {len(repo_apps)} app(s).")
            active_list.extend(repo_apps.keys())
            print("::endgroup::")
            return

        if files[0].lower().endswith('.reseam'):
            new_hashes = process_reseam_zip(files[0], pkg_info)
        else:
            new_hashes = process_zip(files[0], pkg_info)

        # Cleanup downloaded files
        cleanup_bundle_assets()

        old_hashes = hashes[repo_lower].get(channel, {})

        # Check if shared changed
        if old_hashes.get('shared') != new_hashes.get('shared'):
            print(
                f"  Shared patches changed — triggering all {len(repo_apps)} app(s).")
            print(
                f"::notice title=Patch Update [{channel}]::{repo} @ {tag} — shared patches changed, triggering all {len(repo_apps)} app(s)")
            active_list.extend(repo_apps.keys())
        else:
            # Check individual packages
            changed = []
            for toml_key, meta in repo_apps.items():
                pkg_name = meta['pkg']
                if old_hashes.get(pkg_name) != new_hashes.get(pkg_name):
                    changed.append((toml_key, pkg_name))
                    active_list.append(toml_key)
            if changed:
                print(f"  {len(changed)} app(s) changed:")
                for toml_key, pkg_name in changed:
                    print(f"    ✎ {toml_key} ({pkg_name})")
                    print(
                        f"::notice title=Patch Update [{channel}]::{repo} @ {tag} — {toml_key} ({pkg_name}) patches changed")
            else:
                print(
                    f"  No patch changes detected for {len(repo_apps)} app(s).")

        # Save new hashes
        hashes[repo_lower][channel] = new_hashes
        print("::endgroup::")

    except Exception as e:
        print(
            f"  ::warning::Failed to process patches @ {tag}: {e}. Defaulting to trigger all.")
        active_list.extend(repo_apps.keys())
        # Also clean up on failure
        try:
            cleanup_bundle_assets()
        except OSError:
            pass
        print("::endgroup::")


def run():
    try:
        with open('tags_new.json', 'r') as f:
            tags_new = json.load(f)
    except FileNotFoundError:
        tags_new = {}

    # The changed-source diff lives in derive_source_changes.py (run by
    # sync_patch_sources.py) so this step cannot drift from the trigger flags or
    # from the config generator's idea of which sources moved.
    try:
        with open('changed_sources.json', 'r') as f:
            changed = json.load(f)
    except FileNotFoundError:
        print("::error::changed_sources.json missing - the Sync Patch Sources "
              "step must run before this one.")
        raise SystemExit(1)

    moved = {}
    for rec in changed:
        moved.setdefault(rec['key'], {})[rec['channel']] = rec['tag']

    hash_file = 'state/patch_file_hashes.json'
    if os.path.exists(hash_file):
        with open(hash_file, 'r') as f:
            hashes = json.load(f)
    else:
        hashes = {}

    apps_stable, apps_beta, cli_sources = get_app_mappings()

    active_stable = []
    active_beta = []

    for repo_key, channels in moved.items():
        new_info = tags_new.get(repo_key) or {}
        repo = new_info.get('repo', '')
        repo_lower = repo.lower()

        repo_clis = cli_sources.get(repo_lower, set())

        is_diffable = ci_bundle_diffable(repo_clis)

        if repo_lower not in hashes:
            hashes[repo_lower] = {}
        hashes[repo_lower].setdefault('stable', {})
        hashes[repo_lower].setdefault('beta', {})

        if 'stable' in channels:
            evaluate_repo_channel(repo_lower, repo, channels['stable'], 'stable', new_info,
                                  hashes, active_stable, apps_stable, apps_beta, is_diffable, repo_clis)

        if 'beta' in channels:
            evaluate_repo_channel(repo_lower, repo, channels['beta'], 'beta', new_info,
                                  hashes, active_beta, apps_stable, apps_beta, is_diffable, repo_clis)

    jsonfmt.write(hash_file, hashes, sort_keys=True)

    stable_set = list(set(active_stable))
    beta_set = list(set(active_beta))

    jsonfmt.write('active_patch_apps.stable.json', stable_set)

    jsonfmt.write('active_patch_apps.beta.json', beta_set)

    if stable_set or beta_set:
        parts = []
        if stable_set:
            parts.append(f"stable: {', '.join(sorted(stable_set))}")
        if beta_set:
            parts.append(f"beta: {', '.join(sorted(beta_set))}")
        print(
            f"::notice title=Patch Check Summary::Apps queued for build — {' | '.join(parts)}")
    else:
        print(
            "::notice title=Patch Check Summary::No patch changes detected across all repos")


if __name__ == '__main__':
    run()
