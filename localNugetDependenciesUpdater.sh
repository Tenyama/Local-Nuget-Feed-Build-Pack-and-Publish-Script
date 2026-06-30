#!/usr/bin/env bash
set -euo pipefail

# Remember to export LOCAL_NUGET_FEED="~/your/local/nuget/feed/location" in your configuration file (.bashrc, .zshrc)
: "${LOCAL_NUGET_FEED:?LOCAL_NUGET_FEED environment variable is not set}"

command -v dotnet >/dev/null || {
    echo "dotnet not found"
    exit 1
}

command -v python >/dev/null || {
    echo "python not found"
    exit 1
}

ROOT="$(pwd)"

SOLUTIONS=(
    # Input your solutions in here according to your specific Build Order
)

declare -A BUILT_PACKAGES=()
declare -a BUILT_PACKAGE_ORDER=()
BUILT_PACKAGE_COUNT=0

dotnet_package_list_outdated() {
    if dotnet package list --outdated >/dev/null 2>&1; then
        dotnet package list --outdated
    else
        dotnet list package --outdated
    fi
}

read_nupkg_metadata() {
    local nupkg="$1"

    python - "$nupkg" <<'PY' | tr -d '\r'
import sys
import zipfile
import xml.etree.ElementTree as ET

nupkg = sys.argv[1]

with zipfile.ZipFile(nupkg) as z:
    nuspecs = [n for n in z.namelist() if n.endswith(".nuspec")]

    if not nuspecs:
        print(f"[read_nupkg_metadata] No .nuspec found in {nupkg}", file=sys.stderr)
        sys.exit(1)

    root = ET.fromstring(z.read(nuspecs[0]))

    ns = ""
    if root.tag.startswith("{"):
        ns = root.tag.split("}")[0] + "}"

    metadata = root.find(f"{ns}metadata")
    if metadata is None:
        print(f"[read_nupkg_metadata] No metadata element in {nupkg}", file=sys.stderr)
        sys.exit(1)

    package_id_elem = metadata.find(f"{ns}id")
    version_elem = metadata.find(f"{ns}version")

    if package_id_elem is None or version_elem is None:
        print(f"[read_nupkg_metadata] Missing package id/version in {nupkg}", file=sys.stderr)
        sys.exit(1)

    package_id = package_id_elem.text.strip()
    version = version_elem.text.strip()

    print(f"[read_nupkg_metadata] {nupkg} -> {package_id} {version}", file=sys.stderr)

    print(package_id)
    print(version)
PY
}

project_has_outdated_package() {
    local csproj="$1"
    local package_id="$2"
    local dotnet_output="$3"

    DOTNET_OUTPUT="$dotnet_output" python - "$package_id" "$csproj" <<'PY'
import sys
import re
import os

package_id = sys.argv[1].strip()
csproj = sys.argv[2]
text = os.environ["DOTNET_OUTPUT"]

pattern = re.compile(r"^\s*>\s+(\S+)\s+", re.MULTILINE)
outdated_packages = pattern.findall(text)

print(
    f"[project_has_outdated_package] Outdated packages found in {csproj}: {outdated_packages}",
    file=sys.stderr,
)

if package_id in outdated_packages:
    print(
        f"[project_has_outdated_package] MATCH: {csproj} has outdated {package_id}",
        file=sys.stderr,
    )
    sys.exit(0)

print(
    f"[project_has_outdated_package] NO MATCH: {csproj} does not have outdated {package_id}",
    file=sys.stderr,
)

sys.exit(1)
PY
}

update_project_package() {
    local csproj="$1"
    local package_id="$2"
    local version="$3"
    local csproj_dir

    csproj_dir="$(dirname "$csproj")"

    echo "[update] Updating $csproj -> $package_id $version" >&2
    echo "[update] cd $csproj_dir" >&2

    (
        cd "$csproj_dir"

        dotnet package add "$package_id" \
            --version "$version" \
            --source "$LOCAL_NUGET_FEED"
    )
}

update_solution_from_built_packages() {
    local solution="$1"
    local updated=0

    if ((BUILT_PACKAGE_COUNT == 0)); then
        echo "[solution-update] $solution has no previous internal packages to update from" >&2
        return 1
    fi

    echo "[solution-update] Updating $solution from already-built packages" >&2

    while IFS= read -r -d '' csproj; do
        echo "[solution-update] Checking project: $csproj" >&2

        local csproj_dir

        csproj_dir="$(dirname "$csproj")"
        local dotnet_output

        if ! dotnet_output="$(cd "$csproj_dir" && dotnet_package_list_outdated 2>&1)"; then
            echo "[project_has_outdated_package] dotnet package list failed for $csproj" >&2
            echo "$dotnet_output" >&2
            return 1
        fi

        echo "[project_has_outdated_package] Outdated output for $csproj:" >&2
        echo "$dotnet_output" >&2

        for package_id in "${BUILT_PACKAGE_ORDER[@]}"; do
            [[ -n "$package_id" ]] || continue

            local version="${BUILT_PACKAGES[$package_id]}"

            echo "[solution-update] Checking dependency order item: $package_id $version" >&2

            if project_has_outdated_package "$csproj" "$package_id" "$dotnet_output"; then
                update_project_package "$csproj" "$package_id" "$version"
                updated=1
            fi
        done

    done < <(
        find "$ROOT/$solution" \
            -name "*.csproj" \
            -print0
    )

    if ((updated == 1)); then
        echo "[solution-update] $solution had package updates" >&2
        return 0
    fi

    echo "[solution-update] $solution had no package updates" >&2
    return 1
}

project_is_packable_candidate() {
    local csproj="$1"

    python - "$csproj" <<'PY'
import sys
import xml.etree.ElementTree as ET

csproj = sys.argv[1]

try:
    root = ET.parse(csproj).getroot()
except ET.ParseError:
    sys.exit(1)

def local_name(tag):
    return tag.split("}", 1)[-1]

props = {}
for elem in root.iter():
    name = local_name(elem.tag)
    if elem.text:
        props[name] = elem.text.strip()

is_packable = props.get("IsPackable", "").lower()
if is_packable == "false":
    sys.exit(1)

# Skip obvious test/dev projects unless explicitly packable.
lower_path = csproj.lower()
explicit_packable = is_packable == "true"

if not explicit_packable:
    if ".test" in lower_path or "/test" in lower_path or "\\test" in lower_path:
        sys.exit(1)
    if ".dev" in lower_path or "/dev" in lower_path or "\\dev" in lower_path:
        sys.exit(1)

# Treat projects with package metadata as package projects.
if explicit_packable:
    sys.exit(0)

if "PackageId" in props or "Version" in props or "PackageVersion" in props or "GeneratePackageOnBuild" in props:
    sys.exit(0)

sys.exit(1)
PY
}

bump_project_version() {
    local csproj="$1"

    echo "[version-bump] Bumping version in $csproj" >&2

    python - "$csproj" <<'PY'
import sys
import re
from pathlib import Path

csproj = Path(sys.argv[1])
text = csproj.read_text(encoding="utf-8")

def bump(version: str) -> str:
    version = version.strip()
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)(.*)$", version)
    if not m:
        raise ValueError(f"Unsupported version format: {version}")

    major, minor, patch, suffix = m.groups()
    return f"{major}.{minor}.{int(patch) + 1}{suffix}"

def replace_tag(text: str, tag: str):
    pattern = re.compile(rf"(<{tag}>\s*)([^<\s]+)(\s*</{tag}>)")

    match = pattern.search(text)
    if not match:
        return text, False, None, None

    old_version = match.group(2)
    new_version = bump(old_version)

    new_text = pattern.sub(
        rf"\g<1>{new_version}\g<3>",
        text,
        count=1,
    )

    return new_text, True, old_version, new_version

# Prefer PackageVersion because it controls the NuGet package version specifically.
for tag in ("PackageVersion", "Version"):
    new_text, changed, old_version, new_version = replace_tag(text, tag)
    if changed:
        csproj.write_text(new_text, encoding="utf-8")
        print(
            f"[version-bump] {csproj}: {tag} {old_version} -> {new_version}",
            file=sys.stderr,
        )
        sys.exit(0)

# No version tag exists. Insert a default Version into the first PropertyGroup.
m = re.search(r"(<PropertyGroup[^>]*>\s*)", text)
if not m:
    print(f"[version-bump] No PropertyGroup found in {csproj}", file=sys.stderr)
    sys.exit(1)

insert = m.group(1) + "\n    <Version>1.0.1</Version>"
new_text = text[:m.start(1)] + insert + text[m.end(1):]

csproj.write_text(new_text, encoding="utf-8")
print(f"[version-bump] {csproj}: inserted Version 1.0.1", file=sys.stderr)
PY
}

bump_solution_versions() {
    local solution="$1"
    local bumped=0

    echo "[version-bump] Bumping package versions for $solution" >&2

    while IFS= read -r -d '' csproj; do
        if project_is_packable_candidate "$csproj"; then
            bump_project_version "$csproj"
            bumped=1
        else
            echo "[version-bump] Skipping non-package project: $csproj" >&2
        fi
    done < <(
        find "$ROOT/$solution" \
            -name "*.csproj" \
            -print0
    )

    if ((bumped == 0)); then
        echo "[version-bump] No package project found to bump in $solution" >&2
    fi
}

build_solution() {
    local solution_dir="$1"

    cd "$ROOT/$solution_dir"

    local sln
    sln="$(find . -maxdepth 1 -name "*.sln" | head -n 1)"

    if [[ -n "$sln" ]]; then
        dotnet build "$sln" --configuration Release
    else
        dotnet build --configuration Release
    fi

    cd "$ROOT"
}

publish_new_packages_from_solution() {
    local solution="$1"
    local marker="$2"

    echo "[package] Finding packages produced by $solution" >&2

    while IFS= read -r -d '' nupkg; do
        [[ "$nupkg" == *.symbols.nupkg ]] && continue

        mapfile -t metadata < <(read_nupkg_metadata "$nupkg" | tr -d '\r')

        local package_id
        local version

        package_id="$(printf '%s' "${metadata[0]}" | tr -d '\r' | xargs)"
        version="$(printf '%s' "${metadata[1]}" | tr -d '\r' | xargs)"

        echo "[package] Package found: $package_id $version" >&2
        echo "[package] Source package: $nupkg" >&2

        cp -f "$nupkg" "$LOCAL_NUGET_FEED/"

        if [[ -z "${BUILT_PACKAGES[$package_id]+x}" ]]; then
            BUILT_PACKAGE_ORDER+=("$package_id")
            BUILT_PACKAGE_COUNT=$((BUILT_PACKAGE_COUNT + 1))

            echo "[package] Added package to build order: $package_id" >&2
        else
            echo "[package] Package already exists in build order, updating version only: $package_id" >&2
        fi

        BUILT_PACKAGES["$package_id"]="$version"

        echo "[package] Registered built package: $package_id=$version" >&2
        echo "[package] Built package count: $BUILT_PACKAGE_COUNT" >&2
        echo "[package] Current package update order: ${BUILT_PACKAGE_ORDER[*]}" >&2

    done < <(
        find "$ROOT/$solution" \
            -path "*/bin/*" \
            -name "*.nupkg" \
            -newer "$marker" \
            -print0
    )
}

restore_solution() {
    local solution="$1"

    cd "$ROOT/$solution"

    local sln
    sln="$(find . -maxdepth 1 -name "*.sln" | head -n 1)"

    if [[ -n "$sln" ]]; then
        dotnet restore "$sln" --source "$LOCAL_NUGET_FEED"
    else
        dotnet restore --source "$LOCAL_NUGET_FEED"
    fi

    cd "$ROOT"
}

mkdir -p "$LOCAL_NUGET_FEED"

for solution in "${SOLUTIONS[@]}"; do
    echo
    echo "=== Processing $solution ==="

    had_updates=0

    if update_solution_from_built_packages "$solution"; then
        had_updates=1
    fi

    if ((had_updates == 1)); then
        bump_solution_versions "$solution"
    fi

    marker="$(mktemp)"
    touch "$marker"

    build_solution "$solution"
    publish_new_packages_from_solution "$solution" "$marker"

    rm -f "$marker"
done

echo
echo "=== Restoring all solutions ==="

for solution in "${SOLUTIONS[@]}"; do
    restore_solution "$solution"
done

echo "Done."
