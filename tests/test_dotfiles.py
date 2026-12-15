import json
import os
import platform
import shutil
import subprocess
import tempfile
import unittest


def _get_powershell():
    ps = shutil.which("powershell.exe") or shutil.which("pwsh") or shutil.which("powershell")
    if not ps:
        return None
    try:
        res = subprocess.run([ps, "-NoProfile", "-Command", "exit 0"], capture_output=True, timeout=10)
        return ps if res.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def _get_bash():
    if platform.system() == "Windows":
        return None
    return shutil.which("bash")


class TestDotfilesNative(unittest.TestCase):
    def setUp(self):
        self.root_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        self.ps1_path = os.path.join(self.root_dir, "dotfiles", "dotfiles.ps1")
        self.sh_path = os.path.join(self.root_dir, "dotfiles", "dotfiles.sh")

    def _run_ps(self, script_body: str, env: dict, cwd: str | None = None):
        ps = _get_powershell()
        full_cmd = (
            "function log_error { Write-Error ($args -join ' ') -ErrorAction Continue }; "
            f". '{self.ps1_path}'; "
            f"{script_body}; "
            "exit $LASTEXITCODE"
        )
        return subprocess.run(
            [ps, "-NoProfile", "-NonInteractive", "-Command", full_cmd],
            capture_output=True,
            text=True,
            env=env,
            cwd=cwd,
        )

    def _run_bash(self, script_body: str, env: dict):
        bash = _get_bash()
        full_cmd = (
            'log_error() { printf "%s\\n" "$*" >&2; }; '
            f'. "{self.sh_path}"; '
            f"{script_body}"
        )
        return subprocess.run(
            [bash, "-c", full_cmd],
            capture_output=True,
            text=True,
            env=env,
        )

    @unittest.skipUnless(os.name == "nt", "Windows PowerShell dotfiles tests")
    def test_powershell_apply_status_backup_and_save(self):
        ps = _get_powershell()
        if not ps:
            self.skipTest("PowerShell not available")

        with tempfile.TemporaryDirectory() as tmp:
            real_tmp = os.path.realpath(tmp)
            dotfiles_dir = os.path.join(real_tmp, "dotfiles")
            home_dir = os.path.join(real_tmp, "home")
            appdata_dir = os.path.join(home_dir, "AppData", "Roaming")
            localappdata_dir = os.path.join(home_dir, "AppData", "Local")
            os.makedirs(os.path.join(dotfiles_dir, "vscode"))
            os.makedirs(appdata_dir)
            os.makedirs(localappdata_dir)

            with open(os.path.join(dotfiles_dir, ".gitconfig"), "w", encoding="utf-8") as fp:
                fp.write("[user]\nname = Test\n")
            with open(os.path.join(dotfiles_dir, "vscode", "settings.json"), "w", encoding="utf-8") as fp:
                fp.write('{"editor.tabSize": 4}\n')

            manifest = os.path.join(dotfiles_dir, "dotfiles.json")
            with open(manifest, "w", encoding="utf-8") as fp:
                json.dump(
                    {
                        "win": {
                            "hlink": {"~/.gitconfig": ".gitconfig"},
                            "junction": {"$APPDATA/Code/User": "vscode"},
                        },
                        "wsl": {
                            "copy": {"/etc/wsl.conf": {"src": "wsl/etc_wsl.conf", "sudo": True}}
                        },
                    },
                    fp,
                    indent=2,
                )

            env = os.environ.copy()
            env.pop("HOME", None)
            env["USERPROFILE"] = home_dir
            env["APPDATA"] = appdata_dir
            env["LOCALAPPDATA"] = localappdata_dir
            env["PSModuleAnalysisCachePath"] = os.path.join(localappdata_dir, "ModuleAnalysisCache")
            env["DOTFILES"] = dotfiles_dir

            r_apply = self._run_ps(f"dotfiles_apply '{manifest}'", env, cwd=real_tmp)
            self.assertEqual(r_apply.returncode, 0, r_apply.stderr + r_apply.stdout)

            r_status = self._run_ps(f"dotfiles_status '{manifest}'", env, cwd=real_tmp)
            self.assertEqual(r_status.returncode, 0, r_status.stderr + r_status.stdout)
            self.assertIn("[OK", r_status.stdout)

            dst_git = os.path.join(home_dir, ".gitconfig")
            os.unlink(dst_git)
            with open(dst_git, "w", encoding="utf-8") as fp:
                fp.write("diverged local file\n")

            r_broken = self._run_ps(f"dotfiles_status '{manifest}'", env, cwd=real_tmp)
            self.assertEqual(r_broken.returncode, 1)
            self.assertIn("BROKEN-HLINK", r_broken.stdout)

            r_fix = self._run_ps(f"dotfiles_apply '{manifest}'", env, cwd=real_tmp)
            self.assertEqual(r_fix.returncode, 0)
            self.assertTrue(os.path.isfile(dst_git + ".bak"))

            demo_dir = os.path.join(appdata_dir, "DemoApp")
            os.makedirs(demo_dir)
            with open(os.path.join(demo_dir, "cfg.json"), "w", encoding="utf-8") as fp:
                fp.write("{}\n")

            r_save = self._run_ps(f"dotfiles_save '{demo_dir}' --to demoapp --manifest '{manifest}'", env, cwd=real_tmp)
            self.assertEqual(r_save.returncode, 0, r_save.stderr + r_save.stdout)
            self.assertTrue(os.path.isfile(os.path.join(dotfiles_dir, "demoapp", "cfg.json")))
            self.assertTrue(os.path.isjunction(demo_dir))

            ssh_dir = os.path.join(home_dir, ".ssh")
            os.makedirs(ssh_dir, exist_ok=True)
            with open(os.path.join(ssh_dir, "id_rsa"), "w", encoding="utf-8") as fp:
                fp.write("PRIVATE-KEY-TEST\n")
            with open(os.path.join(ssh_dir, "id_rsa.pub"), "w", encoding="utf-8") as fp:
                fp.write("PUBLIC-KEY-TEST\n")
            with open(os.path.join(ssh_dir, "config"), "w", encoding="utf-8") as fp:
                fp.write("Host keepme\n")

            r_gpg_save = self._run_ps(
                f"dotfiles_save '{ssh_dir}' --to ssh-backup.tar.gz.gpg --method gpg --passphrase testpw --manifest '{manifest}'",
                env,
                cwd=real_tmp,
            )
            self.assertEqual(r_gpg_save.returncode, 0, r_gpg_save.stderr + r_gpg_save.stdout)
            gpg_archive = os.path.join(dotfiles_dir, "ssh-backup.tar.gz.gpg")
            self.assertTrue(os.path.isfile(gpg_archive))
            self.assertEqual(self._run_ps(f"dotfiles_status '{manifest}'", env, cwd=real_tmp).returncode, 0)

            old_ts = os.path.getmtime(gpg_archive) - 120
            os.utime(os.path.join(ssh_dir, "id_rsa"), (old_ts, old_ts))
            with open(os.path.join(ssh_dir, "id_rsa"), "w", encoding="utf-8") as fp:
                fp.write("STALE\n")
            os.utime(os.path.join(ssh_dir, "id_rsa"), (old_ts, old_ts))

            r_drift = self._run_ps(f"dotfiles_status '{manifest}'", env, cwd=real_tmp)
            self.assertEqual(r_drift.returncode, 1)
            self.assertIn("date differs on id_rsa", r_drift.stdout)

            r_extract = self._run_ps(f"dotfiles_apply '{manifest}' --yes --passphrase testpw", env, cwd=real_tmp)
            self.assertEqual(r_extract.returncode, 0, r_extract.stderr + r_extract.stdout)
            with open(os.path.join(ssh_dir, "id_rsa"), "r", encoding="utf-8") as fp:
                self.assertEqual(fp.read(), "PRIVATE-KEY-TEST\n")
            with open(os.path.join(ssh_dir, "config"), "r", encoding="utf-8") as fp:
                self.assertEqual(fp.read(), "Host keepme\n")
            self.assertEqual(self._run_ps(f"dotfiles_status '{manifest}'", env, cwd=real_tmp).returncode, 0)

            bad_manifest = os.path.join(real_tmp, "bad.json")
            with open(bad_manifest, "w", encoding="utf-8") as fp:
                json.dump({"posix": {"symlink": {"~/.a": "a"}}}, fp)
            r_bad = self._run_ps(f"dotfiles_status '{bad_manifest}'", env, cwd=real_tmp)
            self.assertNotEqual(r_bad.returncode, 0)

    @unittest.skipIf(os.name == "nt", "POSIX Bash dotfiles tests")
    def test_bash_apply_status_backup_and_save(self):
        bash = _get_bash()
        if not bash:
            self.skipTest("bash not available")

        with tempfile.TemporaryDirectory() as tmp:
            dotfiles_dir = os.path.join(tmp, "dotfiles")
            home_dir = os.path.join(tmp, "home")
            os.makedirs(os.path.join(dotfiles_dir, "wsl"))
            os.makedirs(os.path.join(dotfiles_dir, "gemini", "skills"))
            os.makedirs(os.path.join(home_dir, ".ssh"))

            with open(os.path.join(dotfiles_dir, "wsl", ".gitconfig"), "w", encoding="utf-8") as fp:
                fp.write("[user]\nname = WSL\n")
            with open(os.path.join(dotfiles_dir, "sample.conf"), "w", encoding="utf-8") as fp:
                fp.write("ok=1\n")

            manifest = os.path.join(dotfiles_dir, "dotfiles.json")
            with open(manifest, "w", encoding="utf-8") as fp:
                json.dump(
                    {
                        "win": {"hlink": {"~/.gitconfig": ".gitconfig"}},
                        "wsl": {
                            "symlink": {
                                "~/.gitconfig": "wsl/.gitconfig",
                                "~/.gemini/config/skills": "gemini/skills",
                            },
                            "copy": {"~/sample.conf": {"src": "sample.conf", "mode": "0600"}},
                        },
                    },
                    fp,
                    indent=2,
                )

            env = os.environ.copy()
            env["HOME"] = home_dir
            env["DOTFILES"] = dotfiles_dir
            env["WSL_DISTRO_NAME"] = "Ubuntu"

            r_apply = self._run_bash(f'dotfiles_apply "{manifest}"', env)
            self.assertEqual(r_apply.returncode, 0, r_apply.stderr + r_apply.stdout)
            self.assertTrue(os.path.islink(os.path.join(home_dir, ".gitconfig")))
            self.assertTrue(os.path.islink(os.path.join(home_dir, ".gemini", "config", "skills")))

            r_status = self._run_bash(f'dotfiles_status "{manifest}"', env)
            self.assertEqual(r_status.returncode, 0, r_status.stderr + r_status.stdout)

            ssh_cfg = os.path.join(home_dir, ".ssh", "config")
            with open(ssh_cfg, "w", encoding="utf-8") as fp:
                fp.write("Host *\n  ForwardAgent no\n")

            r_save = self._run_bash(f'dotfiles_save "{ssh_cfg}" --manifest "{manifest}"', env)
            self.assertEqual(r_save.returncode, 0, r_save.stderr + r_save.stdout)
            self.assertTrue(os.path.islink(ssh_cfg))
            self.assertTrue(os.path.isfile(os.path.join(dotfiles_dir, "ssh", "config")))

            ssh_dir = os.path.join(home_dir, ".ssh")
            id_priv = os.path.join(ssh_dir, "id_rsa")
            id_pub = os.path.join(ssh_dir, "id_rsa.pub")
            with open(id_priv, "w", encoding="utf-8") as fp:
                fp.write("WSL-PRIV-KEY\n")
            with open(id_pub, "w", encoding="utf-8") as fp:
                fp.write("WSL-PUB-KEY\n")

            r_gpg_save = self._run_bash(
                f'dotfiles_save "{ssh_dir}" --to ssh-backup.tar.gz.gpg --method gpg --passphrase testpw --manifest "{manifest}"',
                env,
            )
            self.assertEqual(r_gpg_save.returncode, 0, r_gpg_save.stderr + r_gpg_save.stdout)
            gpg_archive = os.path.join(dotfiles_dir, "ssh-backup.tar.gz.gpg")
            self.assertTrue(os.path.isfile(gpg_archive))
            self.assertEqual(self._run_bash(f'dotfiles_status "{manifest}"', env).returncode, 0)

            old_ts = os.path.getmtime(gpg_archive) - 120
            with open(id_priv, "w", encoding="utf-8") as fp:
                fp.write("STALE-WSL\n")
            os.utime(id_priv, (old_ts, old_ts))

            r_drift = self._run_bash(f'dotfiles_status "{manifest}"', env)
            self.assertEqual(r_drift.returncode, 1)
            self.assertIn("date differs on id_rsa", r_drift.stdout)

            r_extract = self._run_bash(f'dotfiles_apply "{manifest}" --yes --passphrase testpw', env)
            self.assertEqual(r_extract.returncode, 0, r_extract.stderr + r_extract.stdout)
            with open(id_priv, "r", encoding="utf-8") as fp:
                self.assertEqual(fp.read(), "WSL-PRIV-KEY\n")
            self.assertEqual(os.stat(id_priv).st_mode & 0o777, 0o600)
            self.assertEqual(os.stat(id_pub).st_mode & 0o777, 0o644)
            self.assertTrue(os.path.islink(ssh_cfg))
            self.assertEqual(self._run_bash(f'dotfiles_status "{manifest}"', env).returncode, 0)

            bad_manifest = os.path.join(tmp, "bad.json")
            with open(bad_manifest, "w", encoding="utf-8") as fp:
                json.dump({"posix": {"symlink": {"~/.a": "a"}}}, fp)
            r_bad = self._run_bash(f'dotfiles_status "{bad_manifest}"', env)
            self.assertNotEqual(r_bad.returncode, 0)

            r_no_jq = self._run_bash(
                f'command() {{ if [[ "${{2:-}}" == "jq" ]]; then return 1; fi; builtin command "$@"; }}; dotfiles_status "{manifest}"',
                env,
            )
            self.assertNotEqual(r_no_jq.returncode, 0)
            self.assertIn("jq is not installed", r_no_jq.stderr)


if __name__ == "__main__":
    unittest.main()
