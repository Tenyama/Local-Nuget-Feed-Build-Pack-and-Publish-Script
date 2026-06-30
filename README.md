# Local-Nuget-Feed-Build-Pack-and-Publish-Script

Automates version propagation and package publishing across multiple interdependent local .NET solutions that consume each other through NuGet packages.

## Motivation

Imagine you have a number of DotNet solutions that depends on one another, when you update the deepest package, you gotta go into **EVERY** solutions and update it, and commit it. Time consuming isn't it.
Well that's literally why I wrote this simple script (which best fit my use case, despite being **VERY** rigid)

## Features

* Builds solutions in dependency order (specified inside the script)
* Detects outdated internal package references
* Updates consuming projects to the latest locally-built package versions
* Automatically bumps NuGet package versions when internal dependencies change
* Publishes generated `.nupkg` files to a local NuGet feed
* Restores all solutions after the update cycle completes
* Preserves dependency ordering across the entire build chain

## Requirements

* .NET SDK
* Python 3
* Bash

## Configuration

Create a local NuGet feed directory and export its location:

```bash
export LOCAL_NUGET_FEED="$HOME/.local/nuget-feed"
```
Or add it into your `.bashrc` 

Update the `SOLUTIONS` array in the script to match your repository structure and dependency order:

```bash
SOLUTIONS=(
    "EventLogger"
    "LTAExtensions"
    "ReaderWriters"
    "SqliteDbManager"
)
```

The order is significant.

Dependencies must appear before the projects that consume them.

## Expected Project Structure

```text
repo-root/
├── EventLogger/
├── LTAExtensions/
├── ReaderWriters/
├── SqliteDbManager/
└── build-and-publish-chain.sh
```

Each solution should produce NuGet packages during build.

## Workflow

For each solution:

1. Check all projects for outdated internal package dependencies.
2. Update references to locally-built package versions.
3. If updates occurred:

   * Increment package version(s).
4. Build the solution.
5. Copy newly generated NuGet packages into the local feed.
6. Register the package version for downstream solutions.

After all solutions are processed:

1. Restore every solution using the updated local feed.

## Versioning

When a solution receives an internal dependency update, package versions are automatically incremented.

Examples:

```text
1.0.5 -> 1.0.6
2.3.14 -> 2.3.15
```

The script prefers:

```xml
<PackageVersion>
```

and falls back to:

```xml
<Version>
```

when necessary.

## Limitations

### Dependency Ordering

The `SOLUTIONS` array acts as the dependency graph.

Incorrect ordering can produce invalid package versions or outdated references.

### Restore Failures

The script relies on:

```bash
dotnet package list --outdated
```

to determine whether package updates are available.

Projects that cannot successfully restore may cause update detection to fail.

### Version Format

Only semantic version formats compatible with:

```text
major.minor.patch
major.minor.patch-suffix
```

are supported.

## Usage

```bash
chmod +x build-and-publish-chain.sh

./build-and-publish-chain.sh
```

## Example

```text
EventLogger
    ↓
LTAExtensions
    ↓
ReaderWriters
    ↓
LtaDbManager
```

When EventLogger produces a new package version:

1. LTAExtensions is updated.
2. LTAExtensions version is bumped.
3. ReaderWriters is updated.
4. ReaderWriters version is bumped.
5. SqliteDbManager is updated.
6. SqliteDbManager version is bumped.

This creates a consistent dependency chain using locally-built packages.

# Dumb bash functions I used to revert or commit the version bumps only
```bash
function git_nuke_the_whole_generation {
    for dir in */; do
        [ -d "$dir/.git" ] || continue
        echo "Cleaning $dir"
        git -C "$dir" reset --hard HEAD
        git -C "$dir" clean -fd
    done
}

function git_commit_update_the_whole_generation {
    for dir in */; do
        [ -d "$dir/.git" ] || continue
        echo "Adding and Committing csproj in $dir"
        git -C "$dir" add *.csproj
        git -C "$dir" commit -m "Update dependency packages"
        git -C "$dir" push
    done
}
```
