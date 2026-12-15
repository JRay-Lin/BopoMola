"""Offline static and YAML security regression suite for the Windows Authenticode
code-signing pipeline (WIN-CODESIGN-1, SEC-01 through SEC-11).
"""

import json
import pathlib
import re
import subprocess
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
RELEASE_YML_PATH = REPO_ROOT / ".github" / "workflows" / "release.yml"
CI_YML_PATH = REPO_ROOT / ".github" / "workflows" / "ci.yml"
SIGN_PS1_PATH = REPO_ROOT / "scripts" / "windows" / "sign-windows.ps1"
TEST_SIGN_PS1_PATH = REPO_ROOT / "scripts" / "windows" / "test-sign-windows.ps1"
CI_CHANGES_PATH = REPO_ROOT / "scripts" / "ci-changes.sh"
MAKEFILE_PATH = REPO_ROOT / "Makefile"

EXPECTED_JSIGN_COMMIT = "524d7dcdb5e6ece2eb6318cb392683fb6a5828ba"
EXPECTED_JSIGN_SHA256 = "9741050bb510536500d0eda6056f0b08c3aa047d10a7eab7e5f6e4214ac60b40"
PINNED_CHECKOUT = "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803"
PINNED_SETUP_JAVA = "actions/setup-java@d1374f8ac74474200d16ef8ecee22c7ae7a51880"
PINNED_UPLOAD = "actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a"
PINNED_DOWNLOAD = "actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c"
PINNED_RUST = "dtolnay/rust-toolchain@7e38f4b43b4db5c8dd498af069a4f6196df1d067"
FULL_SHA_USES_RE = re.compile(r"^[^@\s]+@[0-9a-f]{40}$")


def load_yaml(path: pathlib.Path) -> dict:
    try:
        import yaml  # type: ignore

        with path.open("r", encoding="utf-8") as fh:
            return yaml.safe_load(fh)
    except ModuleNotFoundError:
        try:
            proc = subprocess.run(
                [
                    "ruby",
                    "-ryaml",
                    "-rjson",
                    "-e",
                    "puts JSON.generate(YAML.load_file(ARGV[0]))",
                    str(path),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
        except FileNotFoundError as exc:
            raise RuntimeError(
                "YAML parser required for tools/test_sign_windows_workflow.py: "
                "install PyYAML (pip install pyyaml) or ensure ruby is on PATH"
            ) from exc
        return json.loads(proc.stdout)


def step_text(step: dict) -> str:
    parts = [str(step.get("run", ""))]
    env = step.get("env") or {}
    for k, v in env.items():
        parts.append(f"{k}={v}")
    return "\n".join(parts)


def step_uses_secret(step: dict) -> bool:
    return "secrets." in step_text(step)


def step_uses_win_sign_secret(step: dict) -> bool:
    return "secrets.WIN_SIGN_" in step_text(step)


def normalize_needs(job: dict) -> list[str]:
    needs = job.get("needs", [])
    if isinstance(needs, str):
        return [needs]
    return list(needs)


class TestSignWindowsWorkflowSecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.release = load_yaml(RELEASE_YML_PATH)
        cls.ci = load_yaml(CI_YML_PATH)
        cls.sign_ps1 = SIGN_PS1_PATH.read_text(encoding="utf-8-sig")
        cls.test_sign_ps1 = TEST_SIGN_PS1_PATH.read_text(encoding="utf-8-sig")
        cls.release_raw = RELEASE_YML_PATH.read_text(encoding="utf-8")
        cls.ci_changes = CI_CHANGES_PATH.read_text(encoding="utf-8")
        cls.makefile = MAKEFILE_PATH.read_text(encoding="utf-8")

    # ---- SEC-01: Step-level secret isolation ----
    def test_sec01_sign_windows_step_secret_isolation(self) -> None:
        job = self.release["jobs"]["sign-windows"]
        self.assertEqual(job.get("environment"), "release")
        self.assertNotIn("secrets.", json.dumps(job.get("env") or {}))

        steps = job["steps"]
        signing_steps = [s for s in steps if step_uses_win_sign_secret(s)]
        self.assertEqual(len(signing_steps), 3, "expected exactly 3 signing steps (S1, S2, S3) with WIN_SIGN_* secrets")

        forbidden_in_secret_steps = (
            "cargo ",
            "build-msi.ps1",
            "fetch-models.sh",
            "check-msi.ps1",
            "check-setup.ps1",
        )
        for s in signing_steps:
            run_body = str(s.get("run", ""))
            self.assertIn("sign-windows.ps1", run_body)
            self.assertIn("-Mode SignFiles", run_body)
            for forbidden in forbidden_in_secret_steps:
                self.assertNotIn(
                    forbidden,
                    run_body,
                    f"secret-bearing step {s.get('name')!r} must not invoke {forbidden!r}",
                )

        # Verify S3 passes -WipeCacheOnExit.
        self.assertIn("-WipeCacheOnExit", str(signing_steps[-1].get("run", "")))

        # Every build, pack, model-fetch, wipe, or verification step must have ZERO secrets.
        b2_steps = []
        for s in steps:
            run_body = str(s.get("run", ""))
            if any(
                tok in run_body
                for tok in (
                    "cargo fetch",
                    "cargo build",
                    "build-msi.ps1",
                    "fetch-models.sh",
                    "check-msi.ps1",
                    "check-setup.ps1",
                    "-Mode InitCache",
                    "-Mode WipeCache",
                    "-Mode VerifyFiles",
                )
            ):
                self.assertFalse(
                    step_uses_secret(s),
                    f"non-signing step {s.get('name')!r} must not reference secrets.*",
                )
            if "build-msi.ps1 setup" in run_body:
                b2_steps.append(s)

        self.assertEqual(len(b2_steps), 1, "expected exactly one offline setup.exe build step (B2)")
        self.assertEqual(
            str((b2_steps[0].get("env") or {}).get("CARGO_NET_OFFLINE", "")).lower(),
            "true",
            "Step B2 must set CARGO_NET_OFFLINE: 'true'",
        )

        # sign-windows.ps1 must tightly scope WIN_SIGN_STOREPASS around & java "@$argFile".
        self.assertIn("$env:WIN_SIGN_STOREPASS = $Config.StorePass", self.sign_ps1)
        self.assertIn('java "@$argFile"', self.sign_ps1)
        self.assertIn("Remove-Item -LiteralPath Env:WIN_SIGN_STOREPASS", self.sign_ps1)

    # ---- SEC-02: Zero-argv secret & WIN_SIGN_CARD passing via JDK 21 @argfile ----
    def test_sec02_argfile_and_secret_scrubbing(self) -> None:
        self.assertIn("function Format-JavaArgFileToken", self.sign_ps1)
        self.assertIn("function New-JsignArgFile", self.sign_ps1)
        self.assertIn("$Token.Replace('\\', '\\\\').Replace('\"', '\\\"')", self.sign_ps1)
        self.assertIn("'--storepass'", self.sign_ps1)
        self.assertIn("'env:WIN_SIGN_STOREPASS'", self.sign_ps1)
        self.assertIn("'--keystore'", self.sign_ps1)
        self.assertIn('"@$argFile"', self.sign_ps1)
        self.assertIn("Remove-Item -LiteralPath $argFile -Force", self.sign_ps1)
        self.assertIn("failed to delete signing argfile", self.sign_ps1)
        self.assertIn("function Remove-SecretFromText", self.sign_ps1)
        self.assertNotIn("Sort-Object -Property Length -Descending -Unique", self.sign_ps1)
        self.assertIn("'WIN_SIGN_CARD'", self.sign_ps1)
        # Never enable debug logging on jsign or TLS.
        self.assertNotRegex(self.sign_ps1, r"(?i)(--debug|\s-d\s|-Djavax\.net\.debug)")

    # ---- SEC-03: Masking order, Console.Out, CR/LF/NUL guard, JVM env hygiene ----
    def test_sec03_masking_and_jvm_env_hygiene(self) -> None:
        self.assertIn("$encoded = $Value.Replace('%', '%25')", self.sign_ps1)
        self.assertIn('[Console]::Out.WriteLine("::add-mask::$encoded")', self.sign_ps1)
        self.assertIn("[Console]::Out.Flush()", self.sign_ps1)
        self.assertNotIn("Write-Output", self.sign_ps1)
        # CR/LF/NUL check appears before ::add-mask:: emission in Read-SigningConfig.
        pos_safe = self.sign_ps1.index("Assert-RawEnvSafe -Name 'WIN_SIGN_EMAIL'")
        pos_mask = self.sign_ps1.index("Write-WorkflowMask -Value $secretCandidate")
        self.assertLess(pos_safe, pos_mask)
        for env_var in ("JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "CLASSPATH"):
            self.assertIn(f"'{env_var}'", self.sign_ps1)
        self.assertIn(r"^[^|\s\x00-\x1F\x7F]+@[^|\s\x00-\x1F\x7F]+$", self.sign_ps1)
        self.assertIn(r"^[A-Z2-7]{16,}={0,6}$", self.sign_ps1)
        self.assertIn(r"^[0-9A-Fa-f]{40}$", self.sign_ps1)
        self.assertIn(r"^[0-9]{16}$", self.sign_ps1)

    # ---- SEC-04: SID-based icacls and 7-path cache wipe under if: always() ----
    def test_sec04_cache_acl_and_seven_path_wipe(self) -> None:
        self.assertIn("/inheritance:r", self.sign_ps1)
        self.assertIn('/grant:r "*${userSid}:(OI)(CI)F" /grant:r "*S-1-5-18:(OI)(CI)F"', self.sign_ps1)
        self.assertIn("WindowsIdentity]::GetCurrent().User.Value", self.sign_ps1)
        self.assertIn("[IO.FileAttributes]::ReparsePoint", self.sign_ps1)
        for path_expr in (
            "Join-Path $env:RUNNER_TEMP 'jsign-cache'",
            "Join-Path $env:LOCALAPPDATA 'cache\\jsign'",
            "Join-Path $env:LOCALAPPDATA 'jsign'",
            "Join-Path $env:USERPROFILE '.cache\\jsign'",
            "Join-Path $env:APPDATA 'jsign'",
            "Join-Path (Get-Location).Path '.cache\\jsign'",
            "Join-Path $env:GITHUB_WORKSPACE '.cache\\jsign'",
        ):
            self.assertIn(path_expr, self.sign_ps1)

        steps = self.release["jobs"]["sign-windows"]["steps"]
        wipe_steps = [s for s in steps if "-Mode WipeCache" in str(s.get("run", ""))]
        self.assertEqual(len(wipe_steps), 1, "expected exactly one mandatory WipeCache step (W0)")
        self.assertEqual(wipe_steps[0].get("if"), "always()")
        self.assertFalse(step_uses_secret(wipe_steps[0]))

    # ---- SEC-05: build-windows hardening, sign-windows outputs, and downstream handoff ----
    def test_sec05_build_windows_and_downstream_handoff(self) -> None:
        bw = self.release["jobs"]["build-windows"]
        self.assertNotIn("environment", bw)
        self.assertEqual(bw.get("permissions"), {"contents": "read"})
        self.assertEqual(
            set((bw.get("outputs") or {}).keys()),
            {"version", "product-name", "staging-sums-sha256"},
        )
        bw_uploads = [
            (s.get("with") or {}).get("name")
            for s in bw["steps"]
            if str(s.get("uses", "")).startswith("actions/upload-artifact@")
        ]
        self.assertEqual(bw_uploads, ["windows-unsigned-staging"])
        bw_text = json.dumps(bw)
        self.assertNotIn("windows-unsigned-binaries", bw_text)
        self.assertIn("stage-x64/bin", bw_text)
        self.assertIn("stage-arm64/bin", bw_text)

        sw = self.release["jobs"]["sign-windows"]
        self.assertEqual(set((sw.get("outputs") or {}).keys()), {"version", "sums-sha256"})
        sw_uploads = [
            (s.get("with") or {}).get("name")
            for s in sw["steps"]
            if str(s.get("uses", "")).startswith("actions/upload-artifact@")
        ]
        self.assertEqual(sw_uploads, ["windows-release"])

        for downstream_name in ("sign-windows-feed", "verify-windows-feed", "publish"):
            job = self.release["jobs"][downstream_name]
            needs = normalize_needs(job)
            self.assertIn("sign-windows", needs, f"{downstream_name} must depend on sign-windows")
            self.assertNotIn("build-windows", needs, f"{downstream_name} must not depend on build-windows")
            env = job.get("env") or {}
            self.assertEqual(env.get("WIN_VERSION"), "${{ needs.sign-windows.outputs.version }}")
            self.assertEqual(env.get("WIN_SUMS_SHA256"), "${{ needs.sign-windows.outputs.sums-sha256 }}")
            job_text = "\n".join(str(s.get("run", "")) for s in job["steps"])
            self.assertIn('"$WIN_VERSION" = "$VERSION"', job_text)
            self.assertIn('"$WIN_SUMS_SHA256" =~ ^[0-9a-f]{64}$', job_text)
            self.assertIn('"$GOT_SUMS" = "$WIN_SUMS_SHA256"', job_text)
            self.assertIn("shasum -a 256 -c", job_text)

    # ---- SEC-06: Verify-SignedFile rigor and post-sign MSI extraction check ----
    def test_sec06_verify_signed_file_and_post_sign_gate(self) -> None:
        self.assertIn(r"^\d+\.\d+\.\d+\.\d+$", self.sign_ps1)
        self.assertIn("[version]$_.Name", self.sign_ps1)
        self.assertIn("verify /all /pa /tw /v", self.sign_ps1)
        self.assertIn("Hash of file \\(sha256\\):", self.sign_ps1)
        self.assertIn("Signature Index:\\s*0\\b", self.sign_ps1)
        self.assertIn("Signature Index:\\s*[1-9]\\d*\\b", self.sign_ps1)
        self.assertIn("The signature is timestamped:", self.sign_ps1)
        self.assertIn("Timestamp Verified by:", self.sign_ps1)
        self.assertIn("Get-AuthenticodeSignature", self.sign_ps1)
        self.assertIn("TimeStamperCertificate", self.sign_ps1)

        v1_steps = [
            s
            for s in self.release["jobs"]["sign-windows"]["steps"]
            if s.get("id") == "verify-and-stage"
        ]
        self.assertEqual(len(v1_steps), 1)
        v1_run = str(v1_steps[0].get("run", ""))
        self.assertIn("check-msi.ps1", v1_run)
        self.assertIn("decompiled.wxs", v1_run)
        self.assertIn("Binary[@Id='InstallerCa']", v1_run)
        self.assertIn("installer-ca-verify.dll", v1_run)
        self.assertIn("staging-sums.sha256", v1_run)
        self.assertIn("check-setup.ps1 -Arch x64", v1_run)
        self.assertIn("check-setup.ps1 -Arch arm64", v1_run)
        self.assertIn("-Mode VerifyFiles", v1_run)

    # ---- SEC-07: Concurrency serialization on sign-windows ----
    def test_sec07_sign_windows_concurrency(self) -> None:
        conc = self.release["jobs"]["sign-windows"].get("concurrency")
        self.assertEqual(
            conc,
            {"group": "sign-windows-release", "cancel-in-progress": False, "queue": "max"},
        )

    # ---- SEC-08: Isolated build-jsign, pinned actions, concrete SHA-256 parity ----
    def test_sec08_build_jsign_pinning_and_sha256_parity(self) -> None:
        bj = self.release["jobs"]["build-jsign"]
        self.assertEqual(normalize_needs(bj), ["gate"])
        self.assertEqual(bj.get("permissions"), {})
        self.assertNotIn("environment", bj)
        self.assertNotIn("secrets.", json.dumps(bj))

        # Check exact action pins across build-jsign, build-windows, sign-windows.
        for job_name in ("build-jsign", "build-windows", "sign-windows"):
            for s in self.release["jobs"][job_name]["steps"]:
                uses = s.get("uses")
                if uses:
                    self.assertRegex(
                        uses,
                        FULL_SHA_USES_RE,
                        f"{job_name} step {s.get('name')!r} must pin action by 40-char SHA: {uses}",
                    )

        checkout_step = bj["steps"][0]
        self.assertEqual(checkout_step["uses"], PINNED_CHECKOUT)
        self.assertEqual(checkout_step["with"]["repository"], "ebourg/jsign")
        self.assertEqual(checkout_step["with"]["ref"], EXPECTED_JSIGN_COMMIT)
        self.assertIs(checkout_step["with"]["submodules"], False)
        self.assertIs(checkout_step["with"]["persist-credentials"], False)

        java_step = bj["steps"][1]
        self.assertEqual(java_step["uses"], PINNED_SETUP_JAVA)
        self.assertEqual(java_step["with"]["distribution"], "temurin")
        self.assertEqual(str(java_step["with"]["java-version"]), "21.0.7")

        build_step = bj["steps"][2]
        self.assertEqual(build_step["env"]["JSIGN_EXPECTED_COMMIT"], EXPECTED_JSIGN_COMMIT)
        self.assertEqual(build_step["env"]["JSIGN_EXPECTED_SHA256"], EXPECTED_JSIGN_SHA256)
        build_run = str(build_step["run"])
        self.assertIn("git rev-parse HEAD", build_run)
        self.assertIn("-Dmaven.javadoc.skip=true", build_run)
        self.assertIn("-Dproject.build.outputTimestamp=2026-07-16T08:44:33Z", build_run)

        upload_step = bj["steps"][3]
        self.assertEqual(upload_step["uses"], PINNED_UPLOAD)
        self.assertEqual(upload_step["with"]["name"], "jsign-jar")

        # Verify sign-windows pins identical JDK 21.0.7 and identical hardcoded JSIGN_EXPECTED_SHA256.
        sw_steps = self.release["jobs"]["sign-windows"]["steps"]
        sw_java = [s for s in sw_steps if s.get("uses") == PINNED_SETUP_JAVA]
        self.assertEqual(len(sw_java), 1)
        self.assertEqual(sw_java[0]["with"]["distribution"], "temurin")
        self.assertEqual(str(sw_java[0]["with"]["java-version"]), "21.0.7")

        sw_verify_jar = [
            s for s in sw_steps if "JSIGN_EXPECTED_SHA256" in (s.get("env") or {})
        ]
        self.assertEqual(len(sw_verify_jar), 1)
        self.assertEqual(
            sw_verify_jar[0]["env"]["JSIGN_EXPECTED_SHA256"],
            EXPECTED_JSIGN_SHA256,
        )
        self.assertRegex(EXPECTED_JSIGN_SHA256, r"^[0-9a-f]{64}$")

    # ---- SEC-09: Option A1 parameterization & strict validation ----
    def test_sec09_option_a1_parameterization(self) -> None:
        sw_steps = self.release["jobs"]["sign-windows"]["steps"]
        signing_steps = [s for s in sw_steps if step_uses_win_sign_secret(s)]
        for s in signing_steps:
            env = s.get("env") or {}
            self.assertEqual(env.get("WIN_SIGN_STORETYPE"), "${{ vars.WIN_SIGN_STORETYPE }}")
            self.assertEqual(env.get("WIN_SIGN_TSA_URLS"), "${{ vars.WIN_SIGN_TSA_URLS }}")
            self.assertEqual(env.get("WIN_SIGN_CERT_SHA1"), "${{ vars.WIN_SIGN_CERT_SHA1 }}")

        self.assertIn(r"^[A-Z][A-Z0-9_]{2,31}$", self.sign_ps1)
        self.assertIn("function Test-ValidatedTsaUrls", self.sign_ps1)
        self.assertIn("[UriHostNameType]::Dns", self.sign_ps1)
        self.assertIn(".EndsWith('.local')", self.sign_ps1)
        self.assertIn(".EndsWith('.internal')", self.sign_ps1)

    # ---- SEC-10: Ref/tag & product-name backstops in sign-windows ----
    def test_sec10_ref_and_product_name_backstops(self) -> None:
        sw_steps = self.release["jobs"]["sign-windows"]["steps"]
        prep_run = str(sw_steps[0].get("run", ""))
        self.assertIn('"v$ver" -cne $env:GITHUB_REF_NAME', prep_run)
        self.assertIn("$ver -cne '0.0.0'", prep_run)
        self.assertIn("255.255.65535", prep_run)
        wxs_parity = [s for s in sw_steps if "shanjie.wxs" in str(s.get("run", ""))]
        self.assertEqual(len(wxs_parity), 1)
        self.assertIn("WIN_PRODUCT_NAME", str(wxs_parity[0].get("run", "")))

    # ---- SEC-11: CI wiring, Makefile registration, and ci-changes.sh routing ----
    def test_sec11_ci_wiring_and_change_routing(self) -> None:
        win_steps = self.ci["jobs"]["windows"]["steps"]
        self.assertTrue(
            any(
                "scripts/windows/test-sign-windows.ps1" in str(s.get("run", ""))
                for s in win_steps
            ),
            "ci.yml windows job must run scripts/windows/test-sign-windows.ps1",
        )
        py_steps = self.ci["jobs"]["python"]["steps"]
        self.assertTrue(
            any(
                "tools/test_sign_windows_workflow.py" in str(s.get("run", ""))
                for s in py_steps
            ),
            "ci.yml python job must run tools/test_sign_windows_workflow.py",
        )
        self.assertIn("tools/test_sign_windows_workflow.py", self.makefile)
        self.assertIn(
            "scripts/windows/sign-windows.ps1 | scripts/windows/test-sign-windows.ps1) run=true; win=true; win_msi=true; python=true ;;",
            self.ci_changes,
        )

    # ---- Encoding / BOM / LF / ASCII hygiene ----
    def test_file_encoding_and_line_endings(self) -> None:
        for ps1 in (SIGN_PS1_PATH, TEST_SIGN_PS1_PATH):
            raw = ps1.read_bytes()
            self.assertTrue(raw.startswith(b"\xef\xbb\xbf"), f"{ps1.name} must have UTF-8 BOM")
            self.assertNotIn(b"\r", raw, f"{ps1.name} must be LF-only")
            self.assertTrue(
                all(b < 128 for b in raw[3:]),
                f"{ps1.name} must be pure ASCII after UTF-8 BOM",
            )
        for non_bom in (
            RELEASE_YML_PATH,
            CI_YML_PATH,
            pathlib.Path(__file__).resolve(),
            CI_CHANGES_PATH,
            MAKEFILE_PATH,
        ):
            raw = non_bom.read_bytes()
            self.assertFalse(raw.startswith(b"\xef\xbb\xbf"), f"{non_bom.name} must not have UTF-8 BOM")
            self.assertNotIn(b"\r", raw, f"{non_bom.name} must be LF-only")


if __name__ == "__main__":
    unittest.main()
