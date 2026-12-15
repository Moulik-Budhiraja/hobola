import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
import release


def feed(version, build, body=b'fixture', origin='https://notes.example.org/releases/'):
    return f'''<rss xmlns:sparkle="{release.SPARKLE}"><channel><title>Hobola</title><item>
<title>{version}</title><sparkle:version>{build}</sparkle:version><sparkle:shortVersionString>{version}</sparkle:shortVersionString>
<enclosure url="{origin}Hobola-v{version}-build{build}.dmg" length="{len(body)}" sparkle:edSignature="fixture-signature"/></item></channel></rss>'''.encode()


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.stage, self.public = self.root/'stage', self.root/'public'
        self.stage.mkdir(); self.public.mkdir()
        (self.public/'appcast.xml').write_bytes(feed('0.1.0', 1, origin='https://notes.example.org/'))

    def tearDown(self): self.temp.cleanup()

    def stage_release(self, version='0.2.0', build=2, body=b'fixture'):
        (self.stage/'appcast.xml').write_bytes(feed(version, build, body))
        (self.stage/'release.json').write_text(json.dumps(dict(event_tag='app/v'+version,source_sha=version)))
        (self.stage/f'Hobola-v{version}-build{build}.dmg').write_bytes(body)

    def publish(self):
        release.publish(self.stage, self.public, 'https://notes.example.org')

    def test_other_servers_download_is_rejected(self):
        self.stage_release()
        with self.assertRaises(ValueError):
            release.publish(self.stage, self.public, 'https://another.example')
        for invalid in ['', 'http://example.org', 'https://example.org/', "https://example.org'"]:
            with self.assertRaises(ValueError): release.check_origin(invalid)

    def test_publish_preserves_history_and_retry_is_idempotent(self):
        self.stage_release()
        self.publish()
        first = (self.public/'appcast.xml').read_bytes()
        self.assertEqual([release.field(i,'version') for i in release.items(self.public/'appcast.xml')[2]], ['2','1'])
        self.assertEqual((self.public/'releases/Hobola-v0.2.0-build2.dmg').read_bytes(), b'fixture')
        self.publish()
        self.assertEqual((self.public/'appcast.xml').read_bytes(), first)

    def test_resume_reuses_event_and_repairs_feed_without_rebuilding(self):
        self.stage_release()
        plan=self.stage/'release.json'
        self.assertEqual(release.resume(plan,self.public),'')
        old=(self.public/'appcast.xml').read_bytes()
        self.publish()
        published=(self.public/'appcast.xml').read_bytes()
        self.assertEqual(release.resume(plan,self.public),2)
        (self.public/'appcast.xml').write_bytes(old)
        self.assertEqual(release.resume(plan,self.public),2)
        self.assertEqual((self.public/'appcast.xml').read_bytes(),published)
        self.stage_release('0.3.0',3); self.publish()
        latest=(self.public/'appcast.xml').read_bytes()
        plan.write_text(json.dumps(dict(event_tag='app/v0.2.0',source_sha='0.2.0')))
        self.assertEqual(release.resume(plan,self.public),2)
        self.assertEqual((self.public/'appcast.xml').read_bytes(),latest)
        plan.write_text(json.dumps(dict(event_tag='app/v0.2.0',source_sha='wrong')))
        with self.assertRaises(ValueError): release.resume(plan,self.public)
        plan.write_text(json.dumps(dict(event_tag='app/v0.2.0',source_sha='0.2.0')))
        (self.public/'releases/Hobola-v0.2.0-build2.dmg').write_bytes(b'corrupt')
        with self.assertRaises(ValueError): release.resume(plan,self.public)

    def test_stale_or_colliding_publication_does_not_replace_feed(self):
        self.stage_release(); self.publish()
        original = (self.public/'appcast.xml').read_bytes()
        for version, build, body in [('0.1.5',2,b'fixture'), ('0.2.0',2,b'changed'), ('0.2.0',5,b'fixture')]:
            self.stage_release(version,build,body)
            with self.assertRaises(ValueError): self.publish()
            self.assertEqual((self.public/'appcast.xml').read_bytes(), original)

    def test_missing_download_never_changes_feed(self):
        self.stage_release(); (self.stage/'Hobola-v0.2.0-build2.dmg').unlink()
        original=(self.public/'appcast.xml').read_bytes()
        with self.assertRaises(FileNotFoundError): self.publish()
        self.assertEqual((self.public/'appcast.xml').read_bytes(),original)

    def test_existing_immutable_file_cannot_be_replaced(self):
        self.stage_release()
        (self.public/'releases').mkdir()
        (self.public/'releases/Hobola-v0.2.0-build2.dmg').write_bytes(b'other')
        with self.assertRaises(ValueError): self.publish()
        self.assertEqual(release.next_build(self.public/'appcast.xml','0.2.0'),200000)

    def test_app_rollback_keeps_history_and_uses_higher_build(self):
        self.stage_release('0.2.0',2); self.publish()
        self.stage_release('0.3.0',3); self.publish()
        self.stage_release('0.2.0',4)
        event='app/rollback/20260922T010000Z/to/v0.2.0'
        (self.stage/'release.json').write_text(json.dumps(dict(event_tag=event,source_sha='0.2.0')))
        self.publish()
        entries=release.items(self.public/'appcast.xml')[2]
        self.assertEqual([release.field(i,'version') for i in entries],['4','3','2','1'])
        self.assertEqual(release.field(entries[0],'shortVersionString'),'0.2.0')
        self.assertTrue((self.public.parent/'history'/f'{event}.json').exists())
        self.assertTrue((self.public.parent/'history/app/v0.3.0.json').exists())

    def test_releases_finishing_out_of_order_keep_the_newest_on_top(self):
        # 0.3.0 and 0.2.0 both took their builds before either published.
        build2, build3 = release.next_build(self.public/'appcast.xml','0.2.0'), release.next_build(self.public/'appcast.xml','0.3.0')
        self.assertLess(build2, build3)
        self.stage_release('0.3.0',build3); self.publish()
        self.stage_release('0.2.0',build2); self.publish()
        entries=release.items(self.public/'appcast.xml')[2]
        self.assertEqual([release.field(i,'shortVersionString') for i in entries],['0.3.0','0.2.0','0.1.0'])
        self.assertTrue((self.public/f'releases/Hobola-v0.2.0-build{build2}.dmg').exists())
        # A rollback still goes on top, and the next version goes above it.
        self.assertEqual(release.next_build(self.public/'appcast.xml','0.2.0',rollback=True),build3+1)
        self.assertGreater(release.next_build(self.public/'appcast.xml','0.3.1'),build3+1)

    def test_version_must_increase_and_be_stable(self):
        for version in ['0.1.0','0.0.9','v1.0.0','1.0.0-beta','01.2.3']:
            with self.assertRaises(ValueError): release.next_build(self.public/'appcast.xml',version)


class TagTests(unittest.TestCase):
    def test_tags_must_match_checkout_and_belong_to_main(self):
        with tempfile.TemporaryDirectory() as root:
            original = os.getcwd()
            try:
                os.chdir(root)
                def git(*args):
                    return subprocess.check_output(['git',*args], stderr=subprocess.DEVNULL, text=True).strip()
                git('init'); git('config','user.email','fixture@example.com'); git('config','user.name','Fixture')
                git('commit','--allow-empty','-m','base')
                git('update-ref','refs/remotes/origin/main','HEAD')
                git('tag','app/v1.0.0')
                self.assertEqual(release.check_tag('app/v1.0.0','app'),'1.0.0')
                git('commit','--allow-empty','-m','unmerged')
                git('tag','server/v1.0.0')
                with self.assertRaises(ValueError): release.check_tag('app/v1.0.0','app')
                with self.assertRaises(subprocess.CalledProcessError): release.check_tag('server/v1.0.0','server')
            finally:
                os.chdir(original)


if __name__=='__main__': unittest.main()
