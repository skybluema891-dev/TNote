"""Check exported bundle boundaries using only in-memory test metadata."""
import io
import plistlib
import unittest
import zipfile

import ios_workflow as workflow

SUFFIX = ".ShareExtension"


class IOSPackageTest(unittest.TestCase):
    def check(self, *, identifier, extension_version="9", profile=True):
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, "w") as package:
            root = "Payload/Runner.app/"
            for prefix, bundle, version in [
                (root, workflow.BUNDLE, "9"),
                (root + "PlugIns/Extension.appex/", identifier, extension_version),
            ]:
                package.writestr(prefix + "Info.plist", plistlib.dumps({
                    "CFBundleIdentifier": bundle,
                    "CFBundleShortVersionString": "1.2.3",
                    "CFBundleVersion": version,
                }))
                if profile or prefix == root:
                    package.writestr(prefix + "embedded.mobileprovision", "fixture")
        workflow.check_package(stream, "1.2.3", "9")

    def test_matching_pair(self):
        self.check(identifier=workflow.BUNDLE + SUFFIX)

    def test_reject_wrong_app(self):
        with self.assertRaises(ValueError):
            self.check(identifier="other.app")

    def test_reject_old_extension(self):
        with self.assertRaises(ValueError):
            self.check(identifier=workflow.BUNDLE + SUFFIX, extension_version="8")

    def test_reject_missing_profile(self):
        with self.assertRaises(ValueError):
            self.check(identifier=workflow.BUNDLE + SUFFIX, profile=False)


if __name__ == "__main__":
    unittest.main()
