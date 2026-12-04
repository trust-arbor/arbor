"""Containment regressions for the standalone qualification driver."""

import importlib.util
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock


MODULE_PATH = Path(__file__).with_name("qualify_standalone.py")
SPEC = importlib.util.spec_from_file_location("qualify_standalone", MODULE_PATH)
qualifier = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(qualifier)


class QualificationLocationTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="arbor-qualification-location-")
        self.addCleanup(temporary.cleanup)
        self.sandbox = Path(temporary.name).resolve()
        self.ancestor = self.sandbox / "arbor"
        self.repository = self.ancestor / "tmp/worktrees/standalone"
        self.package = self.repository / "packages/arbor_persistence"
        script = self.package / "scripts/qualify_standalone.py"
        script.parent.mkdir(parents=True)
        script.write_text("# Isolated source-location fixture.\n")
        patch = mock.patch.object(qualifier, "__file__", str(script))
        patch.start()
        self.addCleanup(patch.stop)

        mix = self.sandbox / "pinned-mix"
        mix.write_text("#!/bin/sh\nexit 0\n")
        mix.chmod(0o700)
        self.args = SimpleNamespace(
            mix=mix, adapter="core", database=None, postgres_fixture=None
        )

    def mark_ancestor(self, relative):
        marker = self.ancestor / relative
        marker.parent.mkdir(parents=True)
        marker.write_text("# Isolated Arbor root marker.\n")

    def assert_rejects_source_work(self, work):
        self.assertFalse(work.exists())
        with self.assertRaisesRegex(
            RuntimeError, "^--work-dir must be outside all Arbor source checkouts$"
        ):
            qualifier.validate_locations(self.args, work)
        self.assertFalse(work.exists())

    def test_security_regression_rejects_work_in_canonical_ancestor_checkout(self):
        self.mark_ancestor("packages/arbor_kernel/mix.exs")
        self.assert_rejects_source_work(self.ancestor / "verification/qualification")

    def test_security_regression_rejects_work_in_legacy_ancestor_checkout(self):
        self.mark_ancestor("apps/arbor_kernel/mix.exs")
        self.assert_rejects_source_work(self.ancestor / "verification/qualification")

    def test_rejects_the_ancestor_source_root_itself(self):
        self.mark_ancestor("packages/arbor_kernel/mix.exs")
        with self.assertRaisesRegex(
            RuntimeError, "^--work-dir must be outside all Arbor source checkouts$"
        ):
            qualifier.validate_locations(self.args, self.ancestor)

    def test_rejects_work_in_the_nested_source_checkout_without_a_marker(self):
        self.assert_rejects_source_work(self.repository / "verification/qualification")

    def test_accepts_a_new_work_directory_outside_both_source_checkouts(self):
        self.mark_ancestor("packages/arbor_kernel/mix.exs")
        work = self.sandbox / "outside/qualification"
        self.assertFalse(work.exists())
        locations = qualifier.validate_locations(self.args, work)
        self.assertEqual(locations[:2], (self.package, self.repository))
        self.assertEqual(locations[2], self.args.mix)
        self.assertFalse(work.exists())


class KernelSourceLayoutTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="arbor-qualification-sources-")
        self.addCleanup(temporary.cleanup)
        self.repository = Path(temporary.name)
        self.core = self.repository / "packages/arbor_persistence"

    def test_each_adapter_copies_kernel_as_a_sibling_dependency(self):
        kernel = self.repository / "packages/arbor_kernel"

        for adapter in ("core", "sql", "eventstore"):
            with self.subTest(adapter=adapter):
                selected, package_prefix, sources = qualifier.source_inputs(
                    adapter, self.core, self.repository
                )
                prefix = (
                    "arbor_kernel" if adapter == "core" else "packages/arbor_kernel"
                )
                self.assertIn(
                    (prefix, kernel, ("lib", "mix.exs", "LICENSE", "README.md")),
                    sources,
                )
                self.assertEqual(
                    os.path.normpath(str(Path(package_prefix) / "../arbor_kernel")),
                    prefix,
                )
                expected_selected = (
                    self.core
                    if adapter == "core"
                    else self.repository / "packages" / qualifier.ADAPTERS[adapter]
                )
                self.assertEqual(selected, expected_selected)

    def test_kernel_inputs_are_attested_and_tampering_is_detected(self):
        kernel = self.repository / "packages/arbor_kernel"
        (kernel / "lib").mkdir(parents=True)
        for name in ("mix.exs", "LICENSE", "README.md"):
            (kernel / name).write_text(name)
        record = kernel / "lib/record.ex"
        record.write_text("canonical record")
        (self.repository / ".tool-versions").write_text("elixir 1.18\n")

        _selected, _prefix, sources = qualifier.source_inputs(
            "core", self.core, self.repository
        )
        kernel_source = [item for item in sources if item[1] == kernel]
        expected = qualifier.input_manifest(kernel_source, self.repository / ".tool-versions")
        self.assertIn("arbor_kernel/lib/record.ex", expected)
        self.assertIn("arbor_kernel/mix.exs", expected)

        work = self.repository / "copied"
        (work / "arbor_kernel").mkdir(parents=True)
        for prefix, source, names in kernel_source:
            for name in names:
                qualifier.copy_regular(source / name, work / prefix / name)
        qualifier.copy_regular(self.repository / ".tool-versions", work / ".tool-versions")
        qualifier.write_json(work / "source-manifest.json", expected)
        qualifier.verify_manifest(work, expected, [("arbor_kernel", qualifier.KERNEL_INPUTS)])

        (work / "arbor_kernel/mix.exs").write_text("tampered")
        with self.assertRaisesRegex(RuntimeError, "Copied source SHA-256 manifest changed"):
            qualifier.verify_manifest(work, expected, [("arbor_kernel", qualifier.KERNEL_INPUTS)])


if __name__ == "__main__":
    unittest.main()
