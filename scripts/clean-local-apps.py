#!/usr/bin/env python3
"""Developer cleanup: archive this project's old builds and remove only its LS records.

Default is a read-only plan. Never scans history/preferences or resets Launch Services.
Verified ZIPs retain every regular file before an obsolete build is removed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import zipfile

BUNDLE_ID = 'local.screenpin.app'
INSTALLED = Path('/Applications/Snapin.app')
LSREGISTER = '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'


def matching_bundle(path):
    if path.is_symlink() or not path.is_dir():
        return False
    try:
        with (path / 'Contents/Info.plist').open('rb') as stream:
            info = plistlib.load(stream)
        return info.get('CFBundleIdentifier') == BUNDLE_ID and info.get('CFBundleExecutable') == 'ScreenPin'
    except (OSError, ValueError, plistlib.InvalidFileException):
        return False


def candidates(dist):
    if dist.is_symlink() or not dist.is_dir():
        raise ValueError('Build directory must be a real directory')
    result = []
    for parent, directories, _ in os.walk(dist, followlinks=False):
        for name in list(directories):
            path = Path(parent) / name
            if path.is_symlink():
                directories.remove(name)
                continue
            if path.suffix in ('.app', '.rollback'):
                directories.remove(name)
                if matching_bundle(path):
                    result.append(path)
    return sorted(result)


def registered_paths(dump):
    result = set()
    for block in re.split(r'\n-{20,}\n', dump):
        if not re.search(r'^identifier:\s+local\.screenpin\.app\s*$', block, re.M):
            continue
        match = re.search(r'^path:\s+(.+?)\s+\(0x[0-9a-fA-F]+\)\s*$', block, re.M)
        if match:
            path = Path(match[1])
            if path.is_absolute() and path != INSTALLED:
                result.add(path)
    return sorted(result)


def source_files(source):
    files = {}
    for parent, directories, names in os.walk(source, followlinks=False):
        for name in directories + names:
            path = Path(parent) / name
            if path.is_symlink():
                raise ValueError('Symlink in obsolete build; leave it for explicit inspection')
        for name in names:
            path = Path(parent) / name
            if not path.is_file():
                raise ValueError('Non-regular file in obsolete build')
            files[source.name + '/' + path.relative_to(source).as_posix()] = path
    return files


def verify_archive(source, archive):
    if archive.is_symlink() or not archive.is_file():
        raise ValueError('Archive must be a real file')
    files = source_files(source)
    with zipfile.ZipFile(archive) as zipped:
        if zipped.testzip() is not None:
            raise ValueError('Archive CRC verification failed')
        records = zipped.infolist()
        names = [entry.filename for entry in records]
        if len(names) != len(set(names)):
            raise ValueError('Duplicate archive entries')
        payload = {entry.filename for entry in records
                   if not entry.is_dir() and not entry.filename.startswith('__MACOSX/')}
        if payload != set(files):
            raise ValueError('Archive does not match the complete build payload')
        for name, path in files.items():
            if (zipped.getinfo(name).external_attr >> 16) & 0o777 != path.stat().st_mode & 0o777:
                raise ValueError('Archive file permissions mismatch')
            digest = hashlib.sha256()
            with path.open('rb') as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                    digest.update(chunk)
            archived = hashlib.sha256()
            with zipped.open(name) as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                    archived.update(chunk)
            if archived.digest() != digest.digest():
                raise ValueError('Archive file digest mismatch')


def archive_build(source, dist):
    # Recheck confinement and identity immediately before any mutation. No links
    # may turn an old dist build into the live installation or a user's folder.
    source.relative_to(dist)
    if source == INSTALLED or source.resolve() != source or not matching_bundle(source):
        raise ValueError('Build identity or path changed')
    source_files(source)
    destination = source.with_name(source.name + '.zip')
    if not destination.exists() and not destination.is_symlink():
        with tempfile.TemporaryDirectory(prefix='.archive-', suffix='.noindex', dir=dist) as stage:
            temporary = Path(stage) / 'build.zip'
            subprocess.run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent',
                            str(source), str(temporary)], check=True, capture_output=True)
            verify_archive(source, temporary)
            temporary.chmod(0o600)
            # Hard-link publication is exclusive: never overwrite an existing archive.
            os.link(temporary, destination)
    verify_archive(source, destination)
    if not matching_bundle(source):
        raise ValueError('Build identity changed before removal')
    shutil.rmtree(source)
    return destination


def run(command):
    return subprocess.run(command, check=True, capture_output=True, text=True, timeout=90).stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply', action='store_true')
    args = parser.parse_args()
    dist = Path(__file__).resolve().parent.parent / 'dist'
    builds = candidates(dist)
    paths = registered_paths(run([LSREGISTER, '-dump']))
    print(json.dumps({'mode': 'apply' if args.apply else 'plan', 'obsolete_builds': len(builds),
                      'obsolete_registered_paths': len(paths), 'keep': str(INSTALLED)}, ensure_ascii=False), flush=True)
    if not args.apply:
        return
    if not matching_bundle(INSTALLED):
        raise ValueError('Canonical installed app must be present; nothing was changed')
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(INSTALLED)])
    # Unregister while source URLs still exist, before filesystem notifications
    # can track a move. Missing stale URLs are also safe to unregister by exact ID.
    for path in paths:
        if path.exists() and not matching_bundle(path):
            raise ValueError('Registered path now belongs to a different application')
        run([LSREGISTER, '-u', str(path)])
    archived = []
    for source in builds:
        archived.append(str(archive_build(source, dist)))
    run([LSREGISTER, '-f', str(INSTALLED)])
    remaining = registered_paths(run([LSREGISTER, '-dump']))
    # Some historical URLs are already tombstones and -u cannot resolve them.
    # Garbage collection is distinct from deleting/reseeding the LS database.
    # Never reset the database or disturb another application's registrations.
    if remaining and all(not path.exists() for path in remaining):
        run([LSREGISTER, '-gc'])
        remaining = registered_paths(run([LSREGISTER, '-dump']))
    # The live app is registered last, after garbage collection of stale aliases.
    run([LSREGISTER, '-f', str(INSTALLED)])
    live_remaining = [path for path in remaining if path.exists()]
    report = {'archived_builds': len(archived), 'archives': archived,
              'unregistered_paths': len(paths), 'remaining_noncanonical_registrations': [str(p) for p in live_remaining],
              'orphaned_registration_metadata': [str(p) for p in remaining if not p.exists()],
              'keep': str(INSTALLED)}
    descriptor, name = tempfile.mkstemp(prefix='app-cleanup-', suffix='.json', dir=dist)
    with os.fdopen(descriptor, 'w') as stream:
        json.dump(report, stream, ensure_ascii=False, indent=2)
    print(json.dumps({key: value for key, value in report.items() if key != 'archives'}), flush=True)
    print('Recovery report: ' + name)
    if live_remaining:
        raise RuntimeError('Noncanonical registrations remain; no global database reset was attempted')


if __name__ == '__main__':
    main()
