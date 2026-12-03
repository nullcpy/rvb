#!/usr/bin/env python3
"""Focused regression checks for Reseam's per-app patch-bundle hasher.

Run from the repository root with:
    python3 .github/traces/test_reseam_hash.py
"""
import os
import sys
import tempfile
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'scripts'))
import ci_check_app_patches as watcher
import patchers

YOUTUBE = 'com.google.android.youtube'
MUSIC = 'com.google.android.apps.youtube.music'
PKG_INFO = {YOUTUBE: {}, MUSIC: {}}
FINGERPRINTS = {
    'app.shared.dep': 'a' * 64,
    'app.youtube.patch': 'b' * 64,
    'app.music.patch': 'c' * 64,
    'app.universal.patch': 'd' * 64,
    'app.unconfigured.patch': 'e' * 64,
}


def make_bundle(path, changed_id=None, changed_fingerprint=None, description='Patch'):
    fingerprints = dict(FINGERPRINTS)
    if changed_id is not None:
        fingerprints[changed_id] = changed_fingerprint
    rows = [
        '[bundle]',
        'name = "test-bundle"',
        'format_version = 1',
        'engine = "1.2.1"',
        '',
        '[[patches]]',
        'bundle = "test-bundle"',
        'id = "app.shared.dep"',
        'name = "Shared dependency"',
        'dependencies = []',
        '',
        '[patches.compatibility]',
        'kind = "packages"',
        '',
        '[[patches.compatibility.packages]]',
        f'package = "{YOUTUBE}"',
        'versions = []',
        '',
        '[[patches]]',
        'bundle = "test-bundle"',
        'id = "app.youtube.patch"',
        f'name = "{description}"',
        'dependencies = ["test-bundle/app.shared.dep"]',
        '',
        '[patches.compatibility]',
        'kind = "packages"',
        '',
        '[[patches.compatibility.packages]]',
        f'package = "{YOUTUBE}"',
        'versions = []',
        '',
        '[[patches]]',
        'bundle = "test-bundle"',
        'id = "app.music.patch"',
        'name = "Music patch"',
        'dependencies = ["test-bundle/app.shared.dep"]',
        '',
        '[patches.compatibility]',
        'kind = "packages"',
        '',
        '[[patches.compatibility.packages]]',
        f'package = "{MUSIC}"',
        'versions = []',
        '',
        '[[patches]]',
        'bundle = "test-bundle"',
        'id = "app.universal.patch"',
        'name = "Universal opt-in"',
        'dependencies = []',
        '',
        '[patches.compatibility]',
        'kind = "universal"',
        '',
        '[[patches]]',
        'bundle = "test-bundle"',
        'id = "app.unconfigured.patch"',
        'name = "Not in configured apps"',
        'dependencies = []',
        '',
        '[patches.compatibility]',
        'kind = "packages"',
        '',
        '[[patches.compatibility.packages]]',
        'package = "org.example.unconfigured"',
        'versions = []',
        '',
        '[fingerprints]',
    ]
    for patch_id, fingerprint in fingerprints.items():
        rows.append(f'"{patch_id}" = "{fingerprint}"')
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('manifest.toml', '\n'.join(rows) + '\n')
        archive.writestr('mimetype', 'application/vnd.reseam.bundle')


def make_repo_bundle(directory, fingerprint_updates=None):
    """Create a tiny bundle whose patch refs can exercise the watcher flow."""
    fingerprint_updates = fingerprint_updates or {}
    path = os.path.join(directory, 'test-bundle.reseam')
    rows = [
        '[bundle]', 'name = "test-bundle"', 'format_version = 1',
        'engine = "1.2.1"', '',
        '[[patches]]', 'bundle = "test-bundle"',
        'id = "app.youtube.patch"', 'name = "YouTube patch"',
        'dependencies = []', '', '[patches.compatibility]',
        'kind = "packages"', '', '[[patches.compatibility.packages]]',
        f'package = "{YOUTUBE}"', 'versions = []', '',
        '[[patches]]', 'bundle = "test-bundle"',
        'id = "app.music.patch"', 'name = "Music patch"',
        'dependencies = []', '', '[patches.compatibility]',
        'kind = "packages"', '', '[[patches.compatibility.packages]]',
        f'package = "{MUSIC}"', 'versions = []', '',
        '[fingerprints]',
        f'"app.youtube.patch" = "{fingerprint_updates.get("app.youtube.patch", "a" * 64)}"',
        f'"app.music.patch" = "{fingerprint_updates.get("app.music.patch", "b" * 64)}"',
    ]
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('manifest.toml', '\n'.join(rows) + '\n')
        archive.writestr('mimetype', 'application/vnd.reseam.bundle')
    return path


def hashes_for(**kwargs):
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, 'bundle.reseam')
        make_bundle(path, **kwargs)
        return watcher.process_reseam_zip(path, PKG_INFO)


def main():
    assert patchers.ci_bundle_diffable({'Reseam/reseam'})
    assert patchers.bundle_globs_for_cli_sources({'Reseam/reseam'}) == ['*.reseam']
    assert patchers.ci_bundle_diffable({'MorpheApp/morphe-desktop'})
    assert patchers.bundle_globs_for_cli_sources(
        {'MorpheApp/morphe-desktop'}) == ['*.jar', '*.mpp', '*.rvp']
    assert patchers.ci_bundle_diffable({'ReVanced/revanced-cli'})
    assert patchers.bundle_globs_for_cli_sources(
        {'ReVanced/revanced-cli'}) == ['*.jar', '*.mpp', '*.rvp']
    mixed = {'Reseam/reseam', 'MorpheApp/morphe-desktop'}
    assert not patchers.ci_bundle_diffable(mixed)
    assert patchers.bundle_globs_for_cli_sources(mixed) == ['*.reseam']

    base = hashes_for()
    assert base == hashes_for(), 'hash must be deterministic'

    youtube_change = hashes_for(
        changed_id='app.youtube.patch', changed_fingerprint='0' * 64)
    assert youtube_change[YOUTUBE] != base[YOUTUBE]
    assert youtube_change[MUSIC] == base[MUSIC]
    assert youtube_change['shared'] == base['shared']

    shared_dependency_change = hashes_for(
        changed_id='app.shared.dep', changed_fingerprint='1' * 64)
    assert shared_dependency_change[YOUTUBE] != base[YOUTUBE]
    assert shared_dependency_change[MUSIC] != base[MUSIC]

    universal_change = hashes_for(
        changed_id='app.universal.patch', changed_fingerprint='2' * 64)
    assert universal_change[YOUTUBE] != base[YOUTUBE]
    assert universal_change[MUSIC] != base[MUSIC]

    absent_app_change = hashes_for(
        changed_id='app.unconfigured.patch', changed_fingerprint='3' * 64)
    assert absent_app_change == base

    name_edit = hashes_for(description='Renamed')
    assert name_edit[YOUTUBE] != base[YOUTUBE]

    # Exercise the same changed-hash comparison and app-key queuing used by CI.
    repo = 'owner/repo'
    app_mappings = {repo: {
        'youtube': {'pkg': YOUTUBE},
        'youtube-music': {'pkg': MUSIC},
    }}
    cli_sources = {repo: {'Reseam/reseam'}}
    old_hashes = {repo: {'stable': {}, 'beta': {}}}
    with tempfile.TemporaryDirectory() as directory:
        active = []
        old_cwd = os.getcwd()
        old_run = watcher.subprocess.run
        os.chdir(directory)
        try:
            def fake_download(*_args, **_kwargs):
                make_repo_bundle('.')
                return None

            watcher.subprocess.run = fake_download
            watcher.evaluate_repo_channel(
                repo, repo, 'v1', 'stable', {'repo': repo}, old_hashes,
                active, app_mappings, {}, True, cli_sources[repo])
            assert sorted(active) == ['youtube', 'youtube-music']

            active = []
            watcher.evaluate_repo_channel(
                repo, repo, 'v1', 'stable', {'repo': repo}, old_hashes,
                active, app_mappings, {}, True, cli_sources[repo])
            assert active == []

            def fake_updated_download(*_args, **_kwargs):
                make_repo_bundle(
                    '.',
                    {'app.youtube.patch': 'f' * 64})
                return None

            watcher.subprocess.run = fake_updated_download
            active = []
            watcher.evaluate_repo_channel(
                repo, repo, 'v2', 'stable', {'repo': repo}, old_hashes,
                active, app_mappings, {}, True, cli_sources[repo])
            assert active == ['youtube'], active
        finally:
            watcher.subprocess.run = old_run
            os.chdir(old_cwd)

    print('Reseam per-app hash checks passed')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
