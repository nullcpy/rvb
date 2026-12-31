#!/usr/bin/env python3
import os
import re
import sys
import json
import glob
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from naming import extract_arch, extract_version, normalize_arch  # noqa: E402

# GitHub/Codeberg/Forgejo `/releases/tag/<tag>`, GitLab `/-/releases/<tag>`.
CHANGELOG_URL_RE = re.compile(
    r"^https?://[^/]+/(?P<repo>[^/]+/[^/]+)(?:/-/releases/|/releases/tag/)(?P<tag>.+?)/?$"
)

def load_json(path, default=None):
    if os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception as e:
            print(f"Warning: Could not read {path}: {e}")
    return default if default is not None else {}

def resolve_display_name(target_key, info):
    base_name = info.get("display_name") or target_key
    variant = (info.get("variant") or "").strip()
    sub_variant = (info.get("sub_variant") or "").strip()
    extras = []
    if variant and variant.lower() != "default":
        extras.append(variant)
    if sub_variant:
        extras.append(sub_variant)
    if extras:
        return f"{base_name} ({' - '.join(extras)})"
    return base_name


def _version_sort_key(v):
    """Numeric-aware sort key so `6.12.18` outranks `6.12.9`; non-numeric
    segments fall back to their string form."""
    parts = re.split(r"[.\-]+", str(v))
    return [(0, int(p)) if p.isdigit() else (1, p) for p in parts]


def _tag_from_ref(ref):
    """Best-effort tag from a resolved bundle filename ("patches-1.9.1.mpp")."""
    ref_part = re.sub(r"\.(mpp|jar|rvp|apk|zip)$", "", ref, flags=re.IGNORECASE)
    tag_match = re.search(r"v?\d+(\.\d+)+([.-][a-zA-Z0-9]+)*", ref_part)
    if not tag_match:
        return ""
    matched = tag_match.group(0)
    return matched if matched.startswith("v") else f"v{matched}"


def resolve_patch_sources(info):
    """Every patch source an app was built from, in configured order.

    `patches_source` in build.json holds only the FIRST source (frozen meaning),
    so reading it alone silently drops the rest of a multi-source app. The full
    set is recoverable from the two aggregated fields: `changelog` holds one
    release URL per source (GitHub/Codeberg/Forgejo `/releases/tag/<tag>`,
    GitLab `/-/releases/<tag>`), `patches` holds one `<owner>/<bundle>` ref per
    source whether or not that source got a web URL. Refs are matched on owner
    so a source whose host had no URL keeps its own (linkless) entry instead of
    vanishing, and `patches_source` supplies the repo name for those.
    """
    urls = (info.get("changelog") or "").split()
    refs = (info.get("patches") or "").split()
    named = {}
    for token in (info.get("patches_source") or "").split():
        named.setdefault(token.split("/")[0].lower(), token)

    entries = []
    for url in urls:
        match = CHANGELOG_URL_RE.match(url)
        if not match:
            # A URL whose shape we cannot read is not a source we can name;
            # drop it rather than emit a header with a mangled tag.
            continue
        entries.append({"source": match.group("repo"), "tag": match.group("tag"), "url": url})

    seen_owners = {entry["source"].split("/")[0].lower() for entry in entries}
    for ref in refs:
        owner = ref.split("/")[0]
        if owner.lower() in seen_owners:
            continue
        seen_owners.add(owner.lower())
        entries.append({
            "source": named.get(owner.lower(), owner),
            "tag": _tag_from_ref(ref.split("/")[-1]),
            "url": "",
        })

    if not entries:
        tokens = (info.get("patches_source") or "").split()
        if tokens:
            entries = [{"source": token, "tag": "", "url": ""} for token in tokens]
        elif refs:
            entries = [{"source": refs[0].split("/")[0] if "/" in refs[0] else "Patched", "tag": "", "url": ""}]
        else:
            entries = [{"source": "Patched", "tag": "", "url": ""}]
    return entries


def format_patch_sources(sources):
    """One heading fragment per source: `owner/repo ([tag](url))`."""
    parts = []
    for entry in sources:
        src, tag, url = entry["source"], entry["tag"], entry["url"]
        if tag and url:
            parts.append(f"{src} ([{tag}]({url}))")
        elif tag:
            parts.append(f"{src} ({tag})")
        elif url:
            parts.append(f"{src} ([changelog]({url}))")
        else:
            parts.append(src)
    return ", ".join(parts)


def main():
    next_ver_code = os.environ.get("NEXT_VER_CODE", "").strip()
    github_server = os.environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
    github_repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    # The permanent build mirror lives in another repository (nullcpy/archive).
    # When its name is set, the release note is rendered a second time with ONLY
    # the per-file download-link base swapped to that repo — every other line
    # (headers, the notes block, and the footer's GitHub/Discord/Donate/Website
    # links, which stay pointing at the project's canonical home) is byte-identical
    # to build.md. Unset means no second file: the whole feature is opt-in.
    archive_repo = os.environ.get("ARCHIVE_REPO", "").strip()

    build_dir = Path("build")
    build_json_file = Path("build.json")

    build_info = {}
    if build_json_file.exists():
        try:
            with open(build_json_file, "r", encoding="utf-8") as f:
                build_info = json.load(f)
        except Exception as e:
            print(f"Warning: Could not read {build_json_file}: {e}")

    # Discover actual files in build/
    built_files = []
    if build_dir.exists():
        built_files = [f.name for f in build_dir.iterdir() if f.is_file() and f.suffix.lower() in [".apk", ".zip"]]

    # Map target keys to patch groups.
    # Group: (source, ...) -> { "sources": [ {source, tag, url}, ... ], "apps": { app_name: { "version": str, "apks": [], "modules": [] } } }
    # The key is the FULL source list: a heading names every source its apps were
    # built from, and an app built from fewer sources stays in its own group
    # rather than inheriting a sibling's sources.
    patch_groups = {}

    for target_key, info in build_info.items():
        sources = resolve_patch_sources(info)
        group_key = tuple(entry["source"] for entry in sources)
        if group_key not in patch_groups:
            patch_groups[group_key] = {
                "sources": sources,
                "apps": {}
            }

        # Resolve display name directly from structured build info
        display_name = resolve_display_name(target_key, info)
        version = info.get("version", "")
        file_prefix = info.get("name", "")

        app_entry = {
            "display_name": display_name,
            "version": version,
            "apks": [],
            "modules": []
        }

        # Find matching built files
        # apk format: <file_prefix>-v<version>-<arch>.apk
        # module format: <file_prefix>-module-v<version>-<arch>.zip
        # Each file's version is read from its own name, because a single build
        # can publish one arch at the newest version and another at a fallback.
        for fname in built_files:
            lower = fname.lower()
            prefix_lower = file_prefix.lower()
            if not (lower.startswith(prefix_lower + "-v") or lower.startswith(prefix_lower + "-module-")):
                continue

            file_ver = extract_version(fname, version)

            # Check if apk
            if lower.endswith(".apk") and not "-module-" in lower:
                raw_arch = extract_arch(fname, version)
                norm_arch = normalize_arch(raw_arch)
                app_entry["apks"].append((norm_arch, fname, file_ver))

            # Check if module zip
            elif lower.endswith(".zip") and "-module-" in lower:
                raw_arch = extract_arch(fname, version)
                norm_arch = normalize_arch(raw_arch)
                app_entry["modules"].append((norm_arch, fname, file_ver))

        # Sort architectures consistently: arm64, arm, all, etc.
        arch_priority = {"arm64": 0, "arm": 1, "all": 2, "universal": 3, "x86_64": 4, "x86": 5}
        app_entry["apks"].sort(key=lambda x: arch_priority.get(x[0], 99))
        app_entry["modules"].sort(key=lambda x: arch_priority.get(x[0], 99))

        # Distinct versions present across this app's files, newest first; when
        # there is more than one the header lists them all and each link is tagged.
        _all_vers = [t[2] for t in app_entry["apks"] + app_entry["modules"] if t[2]]
        app_entry["versions"] = sorted(set(_all_vers), key=_version_sort_key, reverse=True)

        if app_entry["apks"] or app_entry["modules"]:
            patch_groups[group_key]["apps"][display_name] = app_entry

    # Notes + footer block — identical for every rendering, so it is computed once
    # and appended to each variant. Nothing here carries a per-file asset link.
    tail = []
    tail.append("---")
    tail.append("")
    tail.append("### ℹ️ Notes")
    tail.append("• Install [MicroG-RE](https://github.com/MorpheApp/MicroG-RE/releases/latest) or [MicroG](https://github.com/ReVanced/GmsCore/releases/latest), required for Google APKs.  ")
    tail.append("• Use [Zygisk Detach](https://github.com/j-hc/zygisk-detach) to stop Play Store from updating Modules.  ")
    tail.append("")
    gh_repo = os.environ.get("GITHUB_REPOSITORY") or "nullcpy/rvb"
    # No built-in link values: a written-in fallback named one specific page or
    # chat, so after a rename or a site move every release body kept advertising a
    # dead link and nothing failed. Each entry now comes from its repo variable
    # alone, and an unset one drops the entry instead of guessing a target.
    discord_link = os.environ.get("RELEASE_NOTES_DISCORD_LINK") or ""
    donate_link = os.environ.get("RELEASE_NOTES_DONATE_LINK") or ""
    website_link = os.environ.get("RELEASE_NOTES_WEBSITE_LINK") or ""
    footer = [f"🌐 [GitHub](https://github.com/{gh_repo})"]
    for label, value, var in (
        (f"💬 [Discord]({discord_link})", discord_link, "RELEASE_NOTES_DISCORD_LINK"),
        (f"☕ [Donate]({donate_link})", donate_link, "RELEASE_NOTES_DONATE_LINK"),
        (f"🔗 [Website]({website_link})", website_link, "RELEASE_NOTES_WEBSITE_LINK"),
    ):
        if value:
            footer.append(label)
        else:
            print(f"Warning: {var} is not set; omitting that link from the release notes.")
    tail.append(" | ".join(footer))
    tail.append("")

    def asset_url(link_repo, fname):
        if link_repo and next_ver_code:
            return f"{github_server}/{link_repo}/releases/download/{next_ver_code}/{fname}"
        return f"./build/{fname}"

    def render(link_repo):
        lines = []
        # Sort groups alphabetically
        sorted_group_keys = sorted(patch_groups.keys())

        for gkey in sorted_group_keys:
            group = patch_groups[gkey]
            apps = group["apps"]
            if not apps:
                continue

            # Header format: ### 🧩 source ([tag](url)), other-source ([tag](url))
            lines.append(f"### 🧩 {format_patch_sources(group['sources'])}")
            lines.append("")

            # List apps in this patch group. A single build can publish one arch at a
            # newer version and another at a fallback, so emit one bullet per distinct
            # version, each listing only the arches actually built at that version
            # (newest first) rather than cramming mixed versions into one line.
            for app_name in sorted(apps.keys()):
                app = apps[app_name]
                by_ver = {}
                for arch, fname, fv in app["apks"]:
                    by_ver.setdefault(fv or app["version"], {"apks": [], "modules": []})["apks"].append((arch, asset_url(link_repo, fname)))
                for arch, fname, fv in app["modules"]:
                    by_ver.setdefault(fv or app["version"], {"apks": [], "modules": []})["modules"].append((arch, asset_url(link_repo, fname)))

                for ver in sorted(by_ver.keys(), key=_version_sort_key, reverse=True):
                    grp = by_ver[ver]
                    ver_str = f" `v{ver}`" if ver else ""
                    lines.append(f"* **{app['display_name']}**{ver_str}")

                    if grp["apks"]:
                        apk_links = " • ".join(f"[{arch}]({url})" for arch, url in grp["apks"])
                        lines.append(f"  * APK: {apk_links}")

                    if grp["modules"]:
                        mod_links = " • ".join(f"[{arch}]({url})" for arch, url in grp["modules"])
                        lines.append(f"  * Module: {mod_links}")

                    lines.append("")

        lines.extend(tail)
        return "\n".join(lines)

    with open("build.md", "w", encoding="utf-8") as f:
        f.write(render(github_repo))
    print("Successfully generated build.md")

    if archive_repo:
        with open("build.archive.md", "w", encoding="utf-8") as f:
            f.write(render(archive_repo))
        print(f"Successfully generated build.archive.md (asset links -> {archive_repo})")

if __name__ == "__main__":
    main()
