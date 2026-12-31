"""Exercise native attach detachment against disposable Unix sockets and PTYs."""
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


ID = 'a' * 64
PREFIX = f'/v1.52/containers/{ID}'


def request(listener, method, route, status, body=b'', hold=False):
    peer, _ = listener.accept()
    peer.settimeout(5)
    with peer.makefile('rb') as stream:
        assert stream.readline().decode().split()[:2] == [method, route]
        for line in stream:
            if line == b'\r\n':
                break
    peer.sendall(b'HTTP/1.1 ' + status + b'\r\nConnection: close\r\n\r\n' + body)
    if hold:
        return peer
    peer.close()


def received(peer, expected):
    data = b''
    while len(data) < len(expected):
        chunk = peer.recv(len(expected) - len(data))
        assert chunk, (expected, data)
        data += chunk
    assert data == expected, (expected, data)


def exercise(wick, home, listener):
    env = dict(HOME=str(home), DOCKER_HOST=f'unix://{home}/sock')
    for flag in ('ctrl-no', 'a,', ',x'):
        result = subprocess.run([wick, 'attach', '--detach-keys', flag, 'demo'],
                                env=env, capture_output=True, timeout=5)
        assert result.returncode != 0, result
        assert not select.select([listener], [], [], 0)[0]

    def attach(args, first, mismatch, finish_prefix, finish_suffix, forwarded, starting=None):
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        child = subprocess.Popen([wick, *args], env=env, stdin=slave, stdout=slave,
                                 stderr=slave)
        try:
            config = dict(Id=ID, Config=dict(Tty=True, OpenStdin=True),
                          HostConfig=dict(AutoRemove=False))
            if starting == 'run':
                request(listener, 'POST', '/v1.52/containers/create', b'201 Created',
                        json.dumps(dict(Id=ID)).encode())
            else:
                request(listener, 'GET', '/v1.52/containers/demo/json', b'200 OK',
                        json.dumps(config).encode())
            with request(listener, 'POST', PREFIX + '/attach?stream=1&stdin=1&stdout=1&stderr=1',
                         b'101 UPGRADED', hold=True) as stream:
                condition = 'next-exit' if starting else 'not-running'
                with request(listener, 'POST', PREFIX + '/wait?condition=' + condition,
                             b'200 OK', hold=True) as waiter:
                    if starting:
                        request(listener, 'POST', PREFIX + '/start', b'204 No Content')
                    request(listener, 'POST', PREFIX + '/resize?h=24&w=80', b'200 OK')
                    os.write(master, first)
                    assert not select.select([stream], [], [], .1)[0], 'leaked partial key'
                    os.write(master, mismatch)
                    received(stream, forwarded)
                    # Force a successful escape across separate reads. The
                    # preceding byte must arrive before the escape completes.
                    os.write(master, b'!' + finish_prefix)
                    received(stream, b'!')
                    assert not select.select([stream], [], [], .1)[0], 'leaked escape prefix'
                    os.write(master, finish_suffix + b'tail')
                    assert child.wait(timeout=5) == (0 if starting else 1)
                    if not starting:
                        assert select.select([master], [], [], 5)[0]
                        assert b'read escape sequence' in os.read(master, 4096)
                    assert stream.recv(1) == b'' and waiter.recv(1) == b''
                    assert termios.tcgetattr(slave) == saved
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
            os.close(slave)
            os.close(master)

    attach(['attach', 'demo', '--detach-keys=ctrl-a,b'], b'\x01', b'x',
           b'\x01', b'b', b'\x01x')
    attach(['container', 'attach', '--detach-keys', 'x', '--detach-keys', 'a,a,b', 'demo'],
           b'aa', b'x', b'aa', b'b', b'aax')
    attach(['attach', 'demo'], b'\x10', b'x', b'\x10', b'\x11', b'\x10x')
    for alias in ([], ['container']):
        attach([*alias, 'start', '-ai', '--detach-keys=ctrl-a,b', 'demo'],
               b'\x01', b'x', b'\x01', b'b', b'\x01x', starting='start')
        attach([*alias, 'run', '-it', '--pull=never', '--detach-keys=ctrl-a,b', 'alpine'],
               b'\x01', b'x', b'\x01', b'b', b'\x01x', starting='run')



    # The same bytes are literal input for non-TTY streams, which still
    # return the process exit status after the output socket closes.
    with subprocess.Popen([wick, 'attach', '--detach-keys=ctrl-a,b', 'demo'],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as child:
        try:
            config = dict(Id=ID, Config=dict(Tty=False, OpenStdin=True),
                          HostConfig=dict(AutoRemove=False))
            request(listener, 'GET', '/v1.52/containers/demo/json', b'200 OK',
                    json.dumps(config).encode())
            with request(listener, 'POST', PREFIX + '/attach?stream=1&stdin=1&stdout=1&stderr=1',
                         b'101 UPGRADED', hold=True) as stream:
                with request(listener, 'POST', PREFIX + '/wait?condition=not-running',
                             b'200 OK', hold=True) as waiter:
                    child.stdin.write(b'\x01b')
                    child.stdin.flush()
                    child.stdin.close()
                    received(stream, b'\x01b')
                    assert stream.recv(1) == b''
                    stream.sendall(struct.pack('>B3xI', 1, 3) + b'out')
                    stream.shutdown(socket.SHUT_WR)
                    waiter.sendall(b'{"StatusCode":7}')
                    waiter.shutdown(socket.SHUT_WR)
                    assert child.wait(timeout=5) == 7
                    assert child.stdout.read() == b'out' and child.stderr.read() == b''
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def runtime(wick, home):
    env = dict(HOME=str(home), PATH=os.environ['PATH'])

    def run(*args, client=(wick,), code=0):
        result = subprocess.run([*client, *args], cwd=home, env=env, capture_output=True,
                                timeout=300)
        assert result.returncode == code, (args, result.stdout, result.stderr)
        return result.stdout.strip().decode()

    def terminal(client, name, keys, escape):
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        child = subprocess.Popen([*client, 'container', 'attach', '--detach-keys', keys, name],
                                 cwd=home, env=env, stdin=slave, stdout=slave, stderr=slave)
        try:
            deadline = time.monotonic() + 10
            while termios.tcgetattr(slave) == saved:
                assert time.monotonic() < deadline and child.poll() is None
                time.sleep(.01)
            line = b'first' if escape else b'last'
            os.write(master, line + b'\n')
            output = bytearray()
            marker = b'got:' + line + b'\r\n'
            while marker not in output:
                assert time.monotonic() < deadline, output
                if select.select([master], [], [], .1)[0]:
                    output.extend(os.read(master, 4096))
            if escape:
                os.write(master, escape[:1])
                time.sleep(.05)
                os.write(master, escape[1:])
            assert child.wait(timeout=10) == (1 if escape else 7), output
            assert termios.tcgetattr(slave) == saved
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
            os.close(master)
            os.close(slave)

    try:
        run('pull', 'alpine')
        docker = ('docker', '-H', run('engine', 'socket'))
        for client in ((wick,), docker):
            name = 'detach-probe'
            run('run', '-dit', '--name', name, 'alpine', 'sh', '-ec',
                'stty -echo; read -r line; echo "got:$line"; '
                'read -r line; echo "got:$line"; exit 7')
            terminal(client, name, 'ctrl-a,b', b'\x01b')
            assert run('inspect', '-f', '{{.State.Running}}', name) == 'true'
            terminal(client, name, 'ctrl-x', None)
            assert run('wait', name) == '7'
            run('rm', name)
        assert not run('ps', '-aq')
    finally:
        run('engine', 'stop')
    print('Verified native and stock Docker detach, running state and reattachment')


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
                exercise(wick, home, listener)
            print('Verified detach key parsing, split prefixes, literal forwarding, exit and terminal restoration')
