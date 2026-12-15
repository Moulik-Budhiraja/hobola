#!/usr/bin/env python3
"""Validate release tags and atomically publish signed feeds. No signing keys live here."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', SPARKLE)


def check_origin(value):
    if not re.fullmatch(r'https://[a-zA-Z0-9.-]+(:[0-9]+)?', value):
        raise ValueError('Set HOBOLA_SERVER_URL to an HTTPS origin without a trailing slash')
    return value


def version(value):
    if not re.fullmatch(r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)', value):
        raise ValueError('Expected a stable X.Y.Z version')
    return tuple(map(int, value.split('.')))


def field(item, name):
    enclosure = item.find('enclosure')
    return item.findtext('{' + SPARKLE + '}' + name) or (enclosure.get('{' + SPARKLE + '}' + name) if enclosure is not None else None)


def items(path):
    root = ET.parse(path).getroot()
    channel = root.find('channel')
    if channel is None:
        raise ValueError('Feed has no channel')
    return root, channel, channel.findall('item')


def version_build(release_version):
    """A build number that rises with the version: 1.2.3 is 100200300.
    The last two digits leave room for rollbacks, which republish an older
    version under a higher build."""
    major, minor, patch = version(release_version)
    return ((major * 1000 + minor) * 1000 + patch) * 100


def next_build(feed, release_version, rollback=False):
    """A forward release's build comes from its version alone, so releases
    that run at the same time never collide, and whichever finishes last
    can't put an older version on top."""
    _, _, releases = items(feed)
    latest = max((int(field(item, 'version')) for item in releases), default=0)
    if rollback:
        return latest + 1
    if releases and version(release_version) <= max(version(field(item, 'shortVersionString')) for item in releases):
        raise ValueError('App version must increase')
    return max(version_build(release_version), latest + 1)


def tag_plan(tag, kind):
    forward = re.fullmatch(kind + r'/v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))', tag)
    rollback = re.fullmatch(kind + r'/rollback/([0-9]{8}T[0-9]{6}Z)/to/v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))', tag)
    if not (forward or rollback):
        raise ValueError('Expected kind/vX.Y.Z or kind/rollback/YYYYMMDDTHHMMSSZ/to/vX.Y.Z')
    value = forward[1] if forward else rollback[2]
    commit = subprocess.check_output(['git', 'rev-parse', tag + '^{commit}'], text=True).strip()
    head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
    if commit != head:
        raise ValueError('Checkout does not match release tag')
    subprocess.run(['git', 'merge-base', '--is-ancestor', commit, 'origin/main'], check=True)
    target = kind + '/v' + value if rollback else tag
    source = subprocess.check_output(['git', 'rev-parse', target + '^{commit}'], text=True).strip()
    subprocess.run(['git', 'merge-base', '--is-ancestor', source, 'origin/main'], check=True)
    return dict(version=value, source_sha=source, event_tag=tag, target_tag=target, rollback=bool(rollback))


def check_tag(tag, kind):
    return tag_plan(tag, kind)['version']


def digest(path):
    with path.open('rb') as stream:
        result = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            result.update(chunk)
        return result.hexdigest()


def atomic(path, data):
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix='.' + path.name)
    try:
        with os.fdopen(fd, 'wb') as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        Path(temporary).unlink(missing_ok=True)


def resume(plan, public):
    """Reuse a published event without rebuilding its signed, immutable bytes."""
    metadata = json.loads(plan.read_text())
    event = metadata['event_tag']
    if not re.fullmatch(r'app/(v[0-9]+\.[0-9]+\.[0-9]+|rollback/[0-9]{8}T[0-9]{6}Z/to/v[0-9]+\.[0-9]+\.[0-9]+)', event):
        raise ValueError('Invalid publication event')
    with (public / '.publish.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        record = public.parent / 'history' / (event + '.json')
        if not record.exists():
            return ''
        saved = json.loads(record.read_text())
        if any(saved.get(key) != value for key, value in metadata.items()):
            raise ValueError('Recorded event provenance differs')
        _, _, history = items(record.with_suffix('.xml'))
        item = next(i for i in history if int(field(i, 'version')) == saved['build'])
        name = f"Hobola-v{field(item, 'shortVersionString')}-build{saved['build']}.dmg"
        if digest(public / 'releases' / name) != saved['sha256']:
            raise ValueError('Recorded artifact is missing or changed')
        previous = items(public / 'appcast.xml')[2] if (public / 'appcast.xml').exists() else []
        if max((int(field(i, 'version')) for i in previous), default=0) < saved['build']:
            atomic(public / 'appcast.xml', record.with_suffix('.xml').read_bytes())
        return saved['build']


def publish(stage, public, origin):
    check_origin(origin)
    public.mkdir(parents=True, exist_ok=True)
    with (public / '.publish.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        incoming_root, incoming_channel, incoming = items(stage / 'appcast.xml')
        if len(incoming) != 1:
            raise ValueError('Stage must contain exactly one release')
        item = incoming[0]
        release_version = field(item, 'shortVersionString')
        version(release_version)
        build = int(field(item, 'version'))
        name = f'Hobola-v{release_version}-build{build}.dmg'
        metadata = json.loads((stage / 'release.json').read_text())
        event = metadata['event_tag']
        if not re.fullmatch(r'app/(v[0-9]+\.[0-9]+\.[0-9]+|rollback/[0-9]{8}T[0-9]{6}Z/to/v[0-9]+\.[0-9]+\.[0-9]+)', event):
            raise ValueError('Invalid publication event')
        rollback = '/rollback/' in event
        if event.rsplit('/v', 1)[-1] != release_version:
            raise ValueError('Tag and app version differ')
        history = public.parent / 'history'
        record = history / (event + '.json')
        if rollback:
            target = json.loads((history / ('app/v' + release_version + '.json')).read_text())
            if target['source_sha'] != metadata['source_sha']:
                raise ValueError('Rollback source does not match original release')
        source = stage / name
        enclosure = item.find('enclosure')
        if enclosure is None or enclosure.get('url') != origin + '/releases/' + name:
            raise ValueError('Unexpected download URL')
        if not enclosure.get('{' + SPARKLE + '}edSignature') or int(enclosure.get('length', '0')) != source.stat().st_size:
            raise ValueError('Missing signature or incorrect artifact length')
        root, channel, previous = items(public / 'appcast.xml') if (public / 'appcast.xml').exists() else (incoming_root, incoming_channel, [])
        if record.exists():
            saved = json.loads(record.read_text())
            destination = public / 'releases' / name
            if saved['sha256'] != digest(source) or saved['build'] != build or saved['source_sha'] != metadata['source_sha'] or not destination.is_file() or digest(destination) != saved['sha256']:
                raise ValueError('Release event already exists with different content')
            # Resume an interrupted publication, but never rewind a newer event.
            if max((int(field(i, 'version')) for i in previous), default=0) < build:
                atomic(public / 'appcast.xml', record.with_suffix('.xml').read_bytes())
            return
        if any(int(field(entry, 'version')) == build for entry in previous):
            # A retry may acknowledge the already published, byte-identical release.
            same = next(entry for entry in previous if int(field(entry, 'version')) == build)
            target = public / 'releases' / name
            if ET.tostring(item) == ET.tostring(same) and target.is_file() and digest(target) == digest(source):
                return
            raise ValueError('Refusing to replace an existing release')
        if any(field(entry, 'shortVersionString') == release_version for entry in previous) and not rollback:
            raise ValueError('This version is already published under another build')
        destination = public / 'releases' / name
        destination.parent.mkdir(exist_ok=True)
        if destination.exists():
            if digest(destination) != digest(source):
                raise ValueError('Immutable artifact already exists with different bytes')
        else:
            # Copy through a temporary path so the server never serves a partial DMG.
            temporary = destination.with_suffix('.upload')
            try:
                shutil.copyfile(source, temporary)
                with temporary.open('rb') as stream:
                    os.fsync(stream.fileno())
                os.chmod(temporary, 0o644)
                os.replace(temporary, destination)
                directory = os.open(destination.parent, os.O_RDONLY)
                try:
                    os.fsync(directory)
                finally:
                    os.close(directory)
            finally:
                temporary.unlink(missing_ok=True)
        if previous:
            # Newest first. A release that finishes after a newer one goes
            # under it, so the feed keeps offering the newest.
            older = [entry for entry in previous if int(field(entry, 'version')) < build]
            position = list(channel).index(older[0]) if older else list(channel).index(previous[-1]) + 1
            channel.insert(position, item)
        published_feed = ET.tostring(root, encoding='utf-8', xml_declaration=True)
        record.parent.mkdir(parents=True, exist_ok=True)
        # Keep a complete feed and provenance for every publication, including rollbacks.
        atomic(record.with_suffix('.xml'), published_feed)
        atomic(record, json.dumps(dict(**metadata, build=build, sha256=digest(source))).encode())
        atomic(public / 'appcast.xml', published_feed)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('check-origin').add_argument('origin')
    tag = commands.add_parser('check-tag')
    tag.add_argument('kind', choices=['app', 'server'])
    tag.add_argument('tag')
    tag.add_argument('--output', type=Path)
    build = commands.add_parser('next-build')
    build.add_argument('feed', type=Path)
    build.add_argument('version')
    build.add_argument('--rollback', action='store_true')
    upload = commands.add_parser('publish')
    upload.add_argument('stage', type=Path)
    upload.add_argument('public', type=Path)
    upload.add_argument('origin')
    retry = commands.add_parser('resume')
    retry.add_argument('plan', type=Path)
    retry.add_argument('public', type=Path)
    args = parser.parse_args()
    if args.command == 'check-origin': check_origin(args.origin)
    elif args.command == 'check-tag':
        plan = tag_plan(args.tag, args.kind)
        if args.output:
            args.output.write_text(json.dumps(plan))
            for key, value in plan.items(): print(f'{key}={str(value).lower() if isinstance(value, bool) else value}')
        else: print(plan['version'])
    elif args.command == 'next-build': print(next_build(args.feed, args.version, args.rollback))
    elif args.command == 'resume': print(resume(args.plan, args.public))
    else: publish(args.stage, args.public, args.origin)
