import os
import pty
import random
import socket
import subprocess
import tempfile
import time
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
ROFI = ROOT / ".build" / "debug" / "rofi"


def resident_identity():
    return f"{os.path.realpath(ROFI)}@{os.stat(ROFI).st_mtime_ns}".encode()


def resident_request(argv, cwd, environment, identity):
    """ADR 0003 wire format: a 4-byte big-endian length, then NUL-terminated
    identity, cwd, argc, argv and environment entries."""
    fields = [identity, cwd, str(len(argv)).encode(), *argv, *environment]
    payload = b"".join(field + b"\0" for field in fields)
    return len(payload).to_bytes(4, "big"), payload


def hermetic_env(home):
    """Fake HOME/XDG tree so a CLI test never reads the developer's real
    config, themes or history. Other variables (PATH, ROFI_RESIDENT_SOCKET)
    pass through from the test process environment."""
    environment = os.environ.copy()
    home = str(home)
    environment.update(
        {
            "HOME": home,
            "XDG_CONFIG_HOME": os.path.join(home, "config"),
            "XDG_DATA_HOME": os.path.join(home, "data"),
            "XDG_CACHE_HOME": os.path.join(home, "cache"),
        }
    )
    return environment


class CLIContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not ROFI.is_file():
            raise RuntimeError(f"build the rofi executable before running {Path(__file__).name}")
        # Keep -show in-process unless a test starts its own server.
        os.environ["ROFI_RESIDENT_SOCKET"] = "/nonexistent/rofi.sock"

    def run_rofi(self, argv0, *arguments, input=b"", env=None):
        if env is None:
            with tempfile.TemporaryDirectory() as home:
                return self.run_rofi(argv0, *arguments, input=input, env=hermetic_env(home))
        return subprocess.run(
            [argv0, *arguments],
            executable=ROFI,
            input=input,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            check=False,
        )

    def test_help(self):
        expected = (
            b"Usage:\n"
            b"  rofi [options]\n"
            b"  rofi -show <mode> [options]\n"
            b"  rofi -dmenu [options]\n"
            b"\n"
            b"General options:\n"
            b"  -help, -h, --help  Show this help and exit.\n"
            b"  -version, -v       Show version and exit.\n"
            b"  -e <message>       Show a native error dialog and exit.\n"
            b"  -markup            Render supported Pango markup in -e.\n"
            b"  -show <mode>       Show an enabled mode.\n"
            b"  -modes <list>      Set enabled modes.\n"
            b"  -dmenu             Read menu entries from standard input.\n"
            b"  -dump-config       Print resolved configuration and exit.\n"
            b"  -resident          Serve -show for later rofi calls until killed.\n"
            b"\n"
            b"Configuration options:\n"
            b"  -config <path>     Load configuration from a file.\n"
            b"  -no-config         Skip configuration loading.\n"
            b"  -theme <theme>     Load a theme by name or path.\n"
            b"  -theme-str <rasi>  Apply an inline Rasi theme fragment.\n"
            b"\n"
            b"Built-in modes:\n"
            b"  run, ssh, drun, combi, keys, filebrowser\n"
        )
        for option in ("-help", "-h", "--help"):
            with self.subTest(option=option):
                result = self.run_rofi("rofi", option, "-config", "/does/not/exist")

                self.assertEqual(result.returncode, 0)
                self.assertEqual(result.stdout, expected)
                self.assertEqual(result.stderr, b"")

    def test_version(self):
        for option in ("-version", "-v"):
            with self.subTest(option=option):
                result = self.run_rofi("rofi", option, "-config", "/does/not/exist")

                self.assertEqual(result.returncode, 0)
                self.assertEqual(result.stdout, b"Version: development\n")
                self.assertEqual(result.stderr, b"")

    def test_error_dialog(self):
        with tempfile.TemporaryDirectory() as home:
            process = subprocess.Popen(
                ["rofi", "-e", "early dialog", "-config", "/does/not/exist"],
                executable=ROFI,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=hermetic_env(home),
            )
            try:
                with self.assertRaises(subprocess.TimeoutExpired):
                    process.communicate(timeout=1)
                self.assertIsNone(process.poll())
            finally:
                process.terminate()
                try:
                    stdout, stderr = process.communicate(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    stdout, stderr = process.communicate(timeout=2)

        self.assertEqual(stdout, b"")
        self.assertEqual(stderr, b"")

    def test_exact_dmenu_basename_starts_dmenu_mode(self):
        result = self.run_rofi("bin/dmenu", "-dump")

        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")

    def test_other_basenames_do_not_start_dmenu_mode(self):
        for argv0 in ("bin/Dmenu", "rofi"):
            with self.subTest(argv0=argv0):
                result = self.run_rofi(argv0, "-dump")
                self.assertEqual(result.returncode, 0)
                self.assertEqual(result.stdout, b"")
                self.assertTrue(result.stderr.startswith(b"rofi: Rofi is unsure what to show.\n"))

    # source/rofi.c:564-595, 956-958: no -show explains itself and exits 0.
    def test_no_show_is_unsure_what_to_show_and_exits_zero(self):
        result = self.run_rofi("rofi", "-modes", "a:/bin/echo")

        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: Rofi is unsure what to show.\n\n"
            b"Please specify the mode you want to show.\n\n"
            b"    rofi -show {mode}\n\n"
            b"The following modes are enabled:\n"
            b"    \xe2\x80\xa2 a\n"
            b"\nThe following modes can be enabled:\n"
            b"    \xe2\x80\xa2 window\n"
            b"    \xe2\x80\xa2 run\n"
            b"    \xe2\x80\xa2 ssh\n"
            b"    \xe2\x80\xa2 drun\n"
            b"    \xe2\x80\xa2 combi\n"
            b"    \xe2\x80\xa2 keys\n"
            b"    \xe2\x80\xa2 filebrowser\n"
            b"\nTo activate a mode, add it to the list in the modes setting.\n",
        )

    # source/rofi.c:564-595: the built-in filebrowser is accepted in the mode
    # list and shown as enabled.
    def test_filebrowser_is_an_enabled_builtin_mode(self):
        result = self.run_rofi("rofi", "-modes", "filebrowser,a:/bin/echo")

        self.assertEqual(result.returncode, 0)
        self.assertIn(
            b"The following modes are enabled:\n    \xe2\x80\xa2 filebrowser\n    \xe2\x80\xa2 a\n",
            result.stderr,
        )

    # source/rofi.c:832-835, 840-857: an unknown name in the mode list.
    def test_unknown_mode_diagnoses_and_exits_dataerr(self):
        result = self.run_rofi("rofi", "-modes", "a:/bin/echo,nope", "-show", "a")

        self.assertEqual(result.returncode, 65)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: The following errors were detected when starting rofi:\n\n\n"
            b"Mode nope is not found.\nThe following modes are known:\n"
            b"        * window\n"
            b"        * run\n"
            b"        * ssh\n"
            b"        * drun\n"
            b"        * combi\n"
            b"        * keys\n"
            b"        * filebrowser\n"
            b"        * +a\n\n",
        )

    # source/rofi.c:946-950, 547-562, 719-739: built-in modes such as windowcd
    # are not ported; the known list names the built-ins window, run, ssh,
    # drun, combi, keys and filebrowser, with window, drun, run and ssh enabled
    # by default.
    def test_show_unimplemented_builtin_diagnoses_and_exits_dataerr(self):
        result = self.run_rofi("rofi", "-show", "windowcd")

        self.assertEqual(result.returncode, 65)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: The following errors were detected when starting rofi:\n\n\n"
            b"Mode windowcd is not found.\nThe following modes are known:\n"
            b"        * +window\n"
            b"        * +run\n"
            b"        * +ssh\n"
            b"        * +drun\n"
            b"        * combi\n"
            b"        * keys\n"
            b"        * filebrowser\n\n",
        )

    # source/rofi.c:564-595, config/config.c:39: with no mode list, window,
    # drun, run and ssh are the enabled defaults.
    def test_window_drun_run_and_ssh_are_the_default_enabled_modes(self):
        result = self.run_rofi("rofi")

        self.assertEqual(result.returncode, 0)
        self.assertIn(
            b"The following modes are enabled:\n"
            b"    \xe2\x80\xa2 window\n    \xe2\x80\xa2 drun\n    \xe2\x80\xa2 run\n    \xe2\x80\xa2 ssh\n"
            b"\nThe following modes can be enabled:\n",
            result.stderr,
        )

    # source/rofi.c:869-888, source/helper.c:774-777: the matching error joins
    # the startup error dialog before -show is read.
    def test_show_with_invalid_matching_diagnoses_and_exits_dataerr(self):
        result = self.run_rofi("rofi", "-modes", "a:/bin/echo", "-show", "nope", "-matching", "bogus")

        self.assertEqual(result.returncode, 65)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: The following errors were detected when starting rofi:\n\n\n"
            b"The configuration failed to validate:\n"
            b"\tconfig.matching=bogus is not a valid matching strategy.\n"
            b"Valid options are: glob, regex, fuzzy, prefix or normal.\n"
            b"Please update your configuration.\n",
        )

    # source/rofi.c:533-545 warns only when stdout is a terminal; then a script
    # that cannot start shows its error instead of the view, and the return
    # code stays 0 (source/rofi.c:201-216, source/modes/script.c:242-246).
    def test_disabled_mode_warning_needs_a_terminal_and_failed_script_exits_zero(self):
        spec = "b:/nonexistent/script"
        failure = (
            b"rofi: Failed to execute: '/nonexistent/script'\n"
            b"Error: 'Failed to execute child process \xe2\x80\x9c/nonexistent/script\xe2\x80\x9d"
            b" (No such file or directory)'\n"
        )
        result = self.run_rofi("rofi", "-show", spec)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, failure)

        controller, terminal = pty.openpty()
        try:
            with tempfile.TemporaryDirectory() as home:
                result = subprocess.run(
                    ["rofi", "-show", spec],
                    executable=ROFI,
                    stdin=subprocess.DEVNULL,
                    stdout=terminal,
                    stderr=subprocess.PIPE,
                    env=hermetic_env(home),
                    check=False,
                )
        finally:
            os.close(terminal)
            os.close(controller)
        self.assertEqual(result.returncode, 0)
        self.assertTrue(result.stderr.startswith(b"Mode \x1b[0;31m" + spec.encode() + b"\x1b[0m is not enabled."))
        self.assertTrue(result.stderr.endswith(failure))

    # source/keyb.c:450-491, source/rofi.c:1271, 840-857: a binding that does
    # not parse joins the startup error dialog, for dmenu too.
    def test_invalid_key_binding_diagnoses_and_exits_dataerr(self):
        result = self.run_rofi("rofi", "-dmenu", "-dump", "-kb-custom-1", "Alt+bogus")

        self.assertEqual(result.returncode, 65)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: The following errors were detected when starting rofi:\n\n\n"
            b"Failed to set binding Alt+bogus for: Custom keybinding 1 (kb-custom-1):\n"
            b"\tUnknown key: bogus\n\n",
        )

    def test_invalid_matching_diagnoses_and_exits_dataerr(self):
        result = self.run_rofi("rofi", "-dmenu", "-dump", "-matching", "bogus,fuzzy,nope")

        self.assertEqual(result.returncode, 65)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: The configuration failed to validate:\n"
            b"\tconfig.matching=bogus is not a valid matching strategy.\n"
            b"Valid options are: glob, regex, fuzzy, prefix or normal.\n"
            b"\tconfig.matching=nope is not a valid matching strategy.\n"
            b"Valid options are: glob, regex, fuzzy, prefix or normal.\n"
            b"Please update your configuration.\n",
        )

    def test_too_many_matching_methods_diagnoses_and_exits_dataerr(self):
        value = "normal,regex,glob,fuzzy,prefix"
        result = self.run_rofi("rofi", "-dmenu", "-dump", "-matching", value)

        self.assertEqual(result.returncode, 65)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: The configuration failed to validate:\n"
            b"\tconfig.matching = " + value.encode() + b" to many matching options enabled.\n"
            b"Please update your configuration.\n",
        )

    def test_separator_preserves_a_non_utf8_argv_byte(self):
        result = self.run_rofi(
            b"rofi",
            b"-dmenu",
            b"-dump",
            b"-sep",
            b"\xff",
            b"-format",
            b"s",
            input=b"alpha\xffbeta",
        )

        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"alpha\nbeta\n")
        self.assertEqual(result.stderr, b"")

    def test_input_opens_the_raw_argument_bytes(self):
        # APFS refuses non-UTF-8 names, so prove the bytes reach open() by
        # planting the U+FFFD name a lossy decode of b"\xff" would open.
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "\ufffd").write_bytes(b"wrong\n")
            path = directory.encode() + b"/\xff"
            result = self.run_rofi(b"rofi", b"-dmenu", b"-dump", b"-input", path)

        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(
            result.stderr,
            b"rofi: Failed to open file: " + directory.encode()
            + b"/\xef\xbf\xbd: No such file or directory\n",
        )

    def test_dump_config(self):
        with tempfile.TemporaryDirectory() as home:
            environment = os.environ.copy()
            environment["HOME"] = home
            environment["XDG_CONFIG_HOME"] = str(Path(home) / "config")
            result = subprocess.run(
                [
                    "rofi",
                    "-dump-config",
                    "-theme-str",
                    "configuration { lines: 4; location: south; } "
                    "window { width: 640px; background-color: #112233; }",
                ],
                executable=ROFI,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=environment,
                check=False,
            )

        self.assertEqual(result.returncode, 0)
        self.assertEqual(
            result.stdout,
            b"configuration {\n"
            b"    lines: 4;\n"
            b"    location: south;\n"
            b"}\n\n"
            b"window {\n"
            b"    background-color: rgba(17, 34, 51, 1);\n"
            b"    width: 640px;\n"
            b"}\n",
        )
        self.assertEqual(result.stderr, b"")

    # ADR 0001 §5: bundled themes live in <prefix>/share/rofi/themes next to
    # <prefix>/bin/rofi, found through a symlink as Homebrew links it.
    def test_bundled_theme_is_found_beside_the_installed_executable(self):
        with tempfile.TemporaryDirectory() as root:
            prefix = Path(root) / "prefix"
            (prefix / "bin").mkdir(parents=True)
            (prefix / "share/rofi/themes").mkdir(parents=True)
            (prefix / "share/rofi/themes/bundled.rasi").write_text("window { width: 321px; }\n")
            executable = prefix / "bin/rofi"
            executable.write_bytes(ROFI.read_bytes())
            executable.chmod(0o755)
            link = Path(root) / "rofi"
            link.symlink_to(executable)
            environment = os.environ.copy()
            environment["HOME"] = root
            environment["XDG_CONFIG_HOME"] = str(Path(root) / "config")
            environment["XDG_DATA_HOME"] = str(Path(root) / "data")
            result = subprocess.run(
                [str(link), "-dump-config", "-theme", "bundled"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=environment,
                check=False,
            )

        self.assertEqual(result.stderr, b"")
        self.assertEqual(result.stdout, b"window {\n    width: 321px;\n}\n")

    # ADR 0001 §2: -dump-config resolves the same sources as a real run, and
    # its warnings, including panel-style ones, still go to stderr.
    def test_dump_config_reports_style_warnings(self):
        with tempfile.TemporaryDirectory() as home:
            environment = os.environ.copy()
            environment["HOME"] = home
            environment["XDG_CONFIG_HOME"] = str(Path(home) / "config")
            result = subprocess.run(
                [
                    "rofi",
                    "-dump-config",
                    "-theme-str",
                    'window { font: "No Such Family Anywhere 12"; }',
                ],
                executable=ROFI,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=environment,
                check=False,
            )

        self.assertEqual(result.returncode, 0)
        self.assertIn(b"window {", result.stdout)
        self.assertEqual(
            result.stderr,
            b"rofi: warning: <theme-str:1>:1:10: font 'No Such Family Anywhere 12' "
            b"is not available; the built-in font is kept\n",
        )

    # ADR 0001 §3-4: the panel style is built before dmenu runs, and a theme
    # value with no native effect warns instead of failing.
    def test_unavailable_theme_font_warns_and_dmenu_still_runs(self):
        with tempfile.TemporaryDirectory() as home:
            environment = os.environ.copy()
            environment["HOME"] = home
            environment["XDG_CONFIG_HOME"] = str(Path(home) / "config")
            result = subprocess.run(
                [
                    "rofi",
                    "-dmenu",
                    "-dump",
                    "-theme-str",
                    'window { font: "No Such Family Anywhere 12"; }',
                ],
                executable=ROFI,
                input=b"a\n",
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=environment,
                check=False,
            )

        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"a\n")
        self.assertEqual(
            result.stderr,
            b"rofi: warning: <theme-str:1>:1:10: font 'No Such Family Anywhere 12' "
            b"is not available; the built-in font is kept\n",
        )

    # ADR 0003: -show sends argv bytes, cwd, environment and its stdio to a
    # resident server and exits with the status the server replies.
    def test_show_forwards_to_a_resident_server(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "s")
            server = socket.socket(socket.AF_UNIX)
            self.addCleanup(server.close)
            server.bind(path)
            server.listen()
            environment = {**os.environ, "ROFI_RESIDENT_SOCKET": path, "PROBE": "x"}
            client = subprocess.Popen(
                [b"rofi", b"-show", b"\xff"], executable=ROFI, cwd=directory, env=environment,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            server.settimeout(10)
            connection, _ = server.accept()
            header, fds, _, _ = socket.recv_fds(connection, 4, 3)
            payload = b""
            while len(payload) < int.from_bytes(header, "big"):
                payload += connection.recv(65536)
            fields = payload.split(b"\0")[:-1]
            argc = int(fields[2])
            os.write(fds[1], b"via server\n")
            for fd in fds:
                os.close(fd)
            connection.send(bytes([7]))
            connection.close()
            stdout, _ = client.communicate(timeout=10)

            self.assertEqual(fields[0], resident_identity())
            self.assertEqual(fields[1], os.path.realpath(directory).encode())
            self.assertEqual(fields[3 : 3 + argc], [b"rofi", b"-show", b"\xff"])
            self.assertIn(b"PROBE=x", fields[3 + argc :])
            self.assertEqual((client.returncode, stdout), (7, b"via server\n"))

            # A busy server answers before reading the request and hangs up.
            # Its answer still counts, even though the client's writes fail:
            # a megabyte of environment cannot fit the socket buffer.
            client = subprocess.Popen(
                [b"rofi", b"-show", b"\xff"], executable=ROFI, cwd=directory,
                env={**environment, "PROBE": "x" * 1_000_000},
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            connection, _ = server.accept()
            connection.send(bytes([1]))
            connection.close()
            stdout, _ = client.communicate(timeout=10)
            self.assertEqual((client.returncode, stdout), (1, b""))

    # ADR 0003: the server runs -show as its client: the client's cwd and
    # environment pick the configuration, and diagnostics reach its stderr. A
    # request from another build is refused without a reply.
    def test_resident_server_runs_show_as_its_client(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "s")
            config = b'* { font: "No Such Family Anywhere 12"; }\n'
            Path(directory, "c.rasi").write_bytes(config)
            Path(directory, "xdg", "rofi").mkdir(parents=True)
            Path(directory, "xdg", "rofi", "config.rasi").write_bytes(config)
            server = subprocess.Popen(
                [ROFI, "-resident"], env={**os.environ, "ROFI_RESIDENT_SOCKET": path},
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            self.addCleanup(server.wait)
            self.addCleanup(server.kill)
            deadline = time.monotonic() + 10
            while not os.path.exists(path) and time.monotonic() < deadline:
                time.sleep(0.05)

            def ask(argv, environment, identity=resident_identity()):
                read_err, write_err = os.pipe()
                with open(os.devnull, "rb") as null, socket.socket(socket.AF_UNIX) as connection:
                    connection.connect(path)
                    header, payload = resident_request(argv, directory.encode(), environment, identity)
                    socket.send_fds(connection, [header], [null.fileno(), null.fileno(), write_err])
                    connection.sendall(payload)
                    os.close(write_err)
                    connection.settimeout(10)
                    reply = connection.recv(1)
                with os.fdopen(read_err, "rb") as stderr:
                    return reply, stderr.read()

            show = [b"rofi", b"-show", b"nope"]
            home = f"HOME={os.environ['HOME']}".encode()
            cases = {
                "cwd": (show + [b"-config", b"./c.rasi"], [home]),
                "environment": (show, [home, f"XDG_CONFIG_HOME={directory}/xdg".encode()]),
            }
            for name, (argv, environment) in cases.items():
                with self.subTest(name):
                    reply, stderr = ask(argv, environment)
                    self.assertEqual(reply, bytes([65]))
                    self.assertIn(b"No Such Family Anywhere", stderr)
                    self.assertIn(b"Mode nope is not found.", stderr)

            self.assertEqual(ask(show, [home], identity=b"other@0"), (b"", b""))
            self.assertIsNone(server.poll())

    # Phase 0 (Bombadil-style): generated argv/stdin combinations must never
    # crash the binary. The seed is fixed by default so PR runs stay
    # deterministic; override ROFI_TEST_SEED for exploratory runs. Only
    # options that exit without showing a panel are generated. Allowed exit
    # codes are the upstream contract: 0 ok, 1 runtime failure, 65
    # EX_DATAERR, and 10-28 for kb-custom-N.
    def test_generated_argv_and_stdin_never_crash(self):
        seed = int(os.environ.get("ROFI_TEST_SEED", "20261209"))
        rng = random.Random(seed)
        allowed = {0, 1, 65} | set(range(10, 29))
        bases = [
            (),
            ("-help",),
            ("-version",),
            ("-modes", "run,drun"),
            ("-modes", "nope"),
            ("-dump-config", "-no-config"),
            ("-show", "nope"),
            ("-show", "windowcd"),
            ("-show", "b:/nonexistent/script"),
            ("-dmenu", "-dump"),
            ("-dmenu", "-dump", "-matching", "bogus"),
            ("-dmenu", "-dump", "-kb-custom-1", "Alt+Return"),
            ("-dmenu", "-dump", "-kb-custom-1", "Alt+bogus"),
        ]
        words = [b"alpha", b"beta gamma", b"", b"\xff", b"z" * 40, b"no trailing newline"]
        for iteration in range(120):
            arguments = list(rng.choice(bases))
            if rng.random() < 0.5:
                arguments += ["-matching", rng.choice(["normal", "fuzzy", "glob", "regex", "bogus"])]
            if "-dmenu" in arguments and rng.random() < 0.3:
                arguments += ["-sep", rng.choice([":", "|", "\n"])]
            stdin = b"\n".join(rng.choice(words) for _ in range(rng.randrange(5)))
            with self.subTest(iteration=iteration, seed=seed, arguments=arguments):
                result = self.run_rofi("rofi", *arguments, input=stdin)
                self.assertGreaterEqual(result.returncode, 0)
                self.assertIn(result.returncode, allowed)


if __name__ == "__main__":
    unittest.main()
