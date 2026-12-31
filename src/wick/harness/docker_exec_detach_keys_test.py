"""Verify exec detach keys with a disposable socket and optional managed runtime."""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time

from docker_attach_detach_keys_test import received


ID = 'a' * 64
CREATE = '/v1.52/containers/demo/exec'
PREFIX = f'/v1.52/exec/{ID}'


def request(listener, method, route, status, response=b'', hold=False):
    peer, _ = listener.accept()
    peer.settimeout(5)
    with peer.makefile('rb') as stream:
        assert stream.readline().decode().split()[:2] == [method, route]
        headers = {}
        for line in stream:
            if line == b'\r\n':
                break
            key, value = line.decode().split(':', 1)
            headers[key.lower()] = value.strip()
        payload = stream.read(int(headers.get('content-length', '0')))
    peer.sendall(b'HTTP/1.1 ' + status + b'\r\nConnection: close\r\n\r\n' + response)
    if hold:
        return peer, json.loads(payload or b'{}')
    peer.close()
    return json.loads(payload or b'{}')


def socket_checks(wick, home, listener):
    env = dict(HOME=str(home), DOCKER_HOST=f'unix://{home}/sock')
    for keys in ('ctrl-no', 'a,', ',x'):
        result = subprocess.run([wick, 'container', 'exec', '--detach-keys', keys,
                                 'demo', 'echo'], env=env, capture_output=True, timeout=5)
        assert result.returncode != 0, result
        assert not select.select([listener], [], [], 0)[0]

    def escape(args, prefix, mismatch, suffix):
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        child = subprocess.Popen([wick, *args, 'demo', 'echo', '--detach-keys=guest'],
                                 env=env, stdin=slave, stdout=slave, stderr=slave)
        try:
            body = request(listener, 'POST', CREATE, b'201 Created',
                           json.dumps(dict(Id=ID)).encode())
            assert body['Cmd'] == ['echo', '--detach-keys=guest']
            assert body['AttachStdin'] and body['Tty'] and body['AttachStdout']
            stream, start = request(listener, 'POST', PREFIX + '/start', b'101 UPGRADED',
                                    hold=True)
            with stream:
                assert start['Tty'] and not start.get('Detach', False)
                os.write(master, prefix)
                assert not select.select([stream], [], [], .1)[0]
                os.write(master, mismatch)
                received(stream, prefix + mismatch)
                os.write(master, b'!' + prefix)
                received(stream, b'!')
                assert not select.select([stream], [], [], .1)[0]
                os.write(master, suffix + b'tail')
                assert child.wait(timeout=5) == 1
                assert stream.recv(1) == b''
                assert b'read escape sequence' in os.read(master, 4096)
                assert termios.tcgetattr(slave) == saved
                assert not select.select([listener], [], [], 0)[0], 'unexpected exec inspect'
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
            os.close(master)
            os.close(slave)

    escape(['container', 'exec', '-it', '--detach-keys=ctrl-a,b'], b'\x01', b'x', b'b')
    escape(['exec', '-it', '--detach-keys=x', '--detach-keys', 'a,a,b'], b'aa', b'x', b'b')
    escape(['exec', '-it', '--detach-keys='], b'\x10', b'x', b'\x11')
    escape(['container', 'exec', '-it'], b'\x10', b'x', b'\x11')

    for command in (["exec"], ["container", "exec"]):
        for flags, tty in ((["-t"], True), (["--tty"], True), (["-t=false"], False),
                           (["--tty=false"], False), (["-t", "--tty=false"], False),
                           (["--tty=false", "-t"], True)):
            with subprocess.Popen([wick, *command, *flags, "-i=false", "demo", "echo"],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                body = request(listener, "POST", CREATE, b"201 Created",
                               json.dumps(dict(Id=ID)).encode())
                assert body["Tty"] is tty and not body["AttachStdin"], body
                stream, start = request(listener, "POST", PREFIX + "/start",
                                        b"101 UPGRADED", hold=True)
                with stream:
                    assert start.get("Tty", False) is tty
                    stream.sendall(b"ok\r\n" if tty else struct.pack(">B3xI", 1, 3) + b"ok\n")
                request(listener, "GET", PREFIX + "/json", b"200 OK",
                        b'{"Running":false,"ExitCode":7}')
                assert child.communicate(timeout=5) == (b"ok\r\n" if tty else b"ok\n", b"")
                assert child.returncode == 7
        for flags, tty in ((["-dit"], True), (["-di", "--tty"], True),
                           (["-dit", "--tty=false"], False)):
            with subprocess.Popen([wick, *command, *flags, "demo", "echo"],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                body = request(listener, "POST", CREATE, b"201 Created",
                               json.dumps(dict(Id=ID)).encode())
                assert body["Tty"] is tty and not body["AttachStdin"], body
                assert not body["AttachStdout"] and not body["AttachStderr"], body
                start = request(listener, "POST", PREFIX + "/start", b"200 OK")
                assert start["Detach"] and start["Tty"] is tty
                assert child.communicate(timeout=5) == (b"", b"")
                assert child.returncode == 0
        rejected = subprocess.run([wick, *command, "-it", "demo", "echo"], env=env,
                                  stdin=subprocess.DEVNULL, capture_output=True, timeout=5)
        assert rejected.returncode != 0
        assert not select.select([listener], [], [], 0)[0]

    # Non-TTY input is literal and the normal exit status is still obtained.
    with subprocess.Popen([wick, 'exec', '-i', '--detach-keys=ctrl-a,b', 'demo', 'cat'],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as child:
        try:
            body = request(listener, 'POST', CREATE, b'201 Created',
                           json.dumps(dict(Id=ID)).encode())
            assert body['AttachStdin'] and not body['Tty']
            stream, _ = request(listener, 'POST', PREFIX + '/start', b'101 UPGRADED', hold=True)
            with stream:
                child.stdin.write(b'\x01b')
                child.stdin.close()
                received(stream, b'\x01b')
                assert stream.recv(1) == b''
                stream.sendall(struct.pack('>B3xI', 1, 2) + b'ok')
                stream.shutdown(socket.SHUT_WR)
            request(listener, 'GET', PREFIX + '/json', b'200 OK',
                    b'{"Running":false,"ExitCode":7}')
            assert child.wait(timeout=5) == 7
            assert child.stdout.read() == b'ok' and child.stderr.read() == b''
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)

    # A custom key does not change detached start or its output attachments.
    with subprocess.Popen([wick, 'container', 'exec', '-dit', '--detach-keys=a',
                           'demo', 'sleep', '1'], env=env) as child:
        try:
            body = request(listener, 'POST', CREATE, b'201 Created',
                           json.dumps(dict(Id=ID)).encode())
            assert not body['AttachStdin'] and not body['AttachStdout'] and body['Tty']
            start = request(listener, 'POST', PREFIX + '/start', b'200 OK')
            assert start['Detach'] and start['Tty']
            assert child.wait(timeout=5) == 0
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def runtime(wick, home):
    env = dict(HOME=str(home), PATH=os.environ['PATH'], TERM='xterm')

    def run(*args):
        return subprocess.check_output([wick, *args], cwd=home, env=env, timeout=90).strip()

    try:
        run('run', '-d', '--name', 'demo', 'alpine', 'sleep', '120')
        docker = ('docker', '-H', run('engine', 'socket').decode())
        for index, client in enumerate(((wick,), docker)):
            marker = f'/tmp/detach-{index}'
            master, slave = pty.openpty()
            saved = termios.tcgetattr(slave)
            script = ('stty -echo; echo ready; read -r line; echo "got:$line"; '
                      'stty -icanon min 0 time 20; '
                      f'test -z "$(dd bs=1 count=1 2>/dev/null)" && echo done >{marker}')
            child = subprocess.Popen([*client, 'container', 'exec', '-it',
                                      '--detach-keys=ctrl-a,b', 'demo', 'sh', '-ec', script],
                                     env=env, cwd=home, stdin=slave, stdout=slave, stderr=slave)
            try:
                output = bytearray()

                def expect(token):
                    deadline = time.monotonic() + 10
                    while token not in output:
                        assert time.monotonic() < deadline and child.poll() is None, output
                        if select.select([master], [], [], .1)[0]:
                            output.extend(os.read(master, 4096))

                expect(b'ready\r\n')
                os.write(master, b'first\n')
                expect(b'got:first\r\n')
                os.write(master, b'\x01')
                time.sleep(.05)
                os.write(master, b'b')
                assert child.wait(timeout=5) == 1
                if client == docker:
                    # Docker leaves Darwin PENDIN set until the next terminal read.
                    fcntl.ioctl(slave, termios.FIONREAD, struct.pack("i", 0))
                actual = termios.tcgetattr(slave)
                assert actual == saved, (client, actual, saved)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)
                os.close(master)
                os.close(slave)
            # The guest command should finish independently, without an injected EOF.
            for _ in range(60):
                result = subprocess.run([wick, 'exec', 'demo', 'cat', marker], env=env,
                                        capture_output=True, timeout=10)
                if result.returncode == 0:
                    assert result.stdout == b'done\n', result
                    break
                time.sleep(.1)
            else:
                raise AssertionError(f'exec did not finish after detach: {marker}')
        assert run('inspect', '-f', '{{.State.Running}}', 'demo') == b'true'
        run('rm', '-f', 'demo')
    finally:
        run('engine', 'stop')


if __name__ == '__main__':
    wick = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
        home = Path(directory)
        if '--runtime' in sys.argv[2:]:
            runtime(wick, home)
        else:
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(str(home / 'sock'))
                listener.listen()
                listener.settimeout(5)
                socket_checks(wick, home, listener)
            print('Verified exec detach keys, terminal restoration, literal input and detached start')
