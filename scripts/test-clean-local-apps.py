import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location('cleanup', Path(__file__).with_name('clean-local-apps.py'))
cleanup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cleanup)


class CleanupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='snapin-cleanup-test-')
        self.root = Path(self.temp.name).resolve()

    def tearDown(self):
        self.temp.cleanup()

    def bundle(self, name='Snapin.app', identifier=cleanup.BUNDLE_ID):
        app = self.root / name
        (app / 'Contents').mkdir(parents=True)
        with (app / 'Contents/Info.plist').open('wb') as stream:
            plistlib.dump({'CFBundleIdentifier': identifier, 'CFBundleExecutable': 'ScreenPin'}, stream)
        (app / 'Contents/binary').write_bytes(b'synthetic executable\x00\xff')
        return app

    def zip(self, source, archive, missing=False):
        with zipfile.ZipFile(archive, 'w') as zipped:
            for name, path in cleanup.source_files(source).items():
                if missing and name.endswith('/binary'):
                    continue
                zipped.write(path, name)

    def test_inventory_only_matching_bundles_and_no_link_traversal(self):
        app = self.bundle()
        self.bundle('Other.app', 'example.other')
        backup = self.bundle('Snapin.rollback')
        (self.root / 'Linked.app').symlink_to(app, target_is_directory=True)
        self.assertEqual(cleanup.candidates(self.root), sorted([app, backup]))

    def test_records_filter_exact_identity_and_keep_installed(self):
        dump = '\n------------------------------\n'.join([
            'identifier: local.screenpin.app\npath: /Applications/Snapin.app (0x12)',
            'identifier: local.screenpin.app\npath: /Volumes/Snapin/Snapin.app (0x13)',
            'identifier: local.screenpin.app.extra\npath: /Applications/Other.app (0x14)',
            'identifier: example.other\npath: /tmp/Other.app (0x15)'])
        self.assertEqual(cleanup.registered_paths(dump), [Path('/Volumes/Snapin/Snapin.app')])

    def test_existing_valid_archive_keeps_recovery_and_removes_only_build(self):
        app = self.bundle()
        archive = app.with_name(app.name + '.zip')
        self.zip(app, archive)
        self.assertEqual(cleanup.archive_build(app, self.root), archive)
        self.assertFalse(app.exists())
        with zipfile.ZipFile(archive) as zipped:
            self.assertEqual(zipped.read('Snapin.app/Contents/binary'), b'synthetic executable\x00\xff')

    def test_missing_or_modified_archive_never_removes_original(self):
        app = self.bundle()
        archive = app.with_name(app.name + '.zip')
        self.zip(app, archive, missing=True)
        with self.assertRaises(ValueError):
            cleanup.archive_build(app, self.root)
        self.assertTrue(app.exists())

    def test_symlinks_and_outside_root_never_remove_original(self):
        app = self.bundle()
        with self.assertRaises(ValueError):
            cleanup.archive_build(app, self.root / 'different')
        archive = app.with_name(app.name + '.zip')
        archive.symlink_to(self.root / 'missing.zip')
        with self.assertRaises(ValueError):
            cleanup.archive_build(app, self.root)
        self.assertTrue(app.exists())

    def test_archive_without_original_executable_mode_keeps_original(self):
        app = self.bundle()
        archive = app.with_name(app.name + '.zip')
        self.zip(app, archive)
        (app / 'Contents/binary').chmod(0o755)
        with self.assertRaises(ValueError):
            cleanup.archive_build(app, self.root)
        self.assertTrue(app.exists())

    def test_real_ditto_archive_roundtrip_before_removal(self):
        app = self.bundle()
        archive = cleanup.archive_build(app, self.root)
        self.assertFalse(app.exists())
        self.assertEqual(archive.stat().st_mode & 0o777, 0o600)
        with zipfile.ZipFile(archive) as zipped:
            self.assertIsNone(zipped.testzip())
            self.assertEqual(zipped.read('Snapin.app/Contents/binary'), b'synthetic executable\x00\xff')


if __name__ == '__main__':
    unittest.main()
