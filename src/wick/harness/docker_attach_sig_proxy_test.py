"""Verify attach signal forwarding against a disposable Engine API socket."""
from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile

from docker_attach_detach_keys_test import ID, PREFIX, request


@contextmanager
def attached(wick, home, listener, args, tty=False):
    env = dict(HOME=str(home), DOCKER_HOST=f'unix://{home}/sock')
    with subprocess.Popen([wick, *args], env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            config = dict(Id=ID, Config=dict(Tty=tty, OpenStdin='--no-stdin' in args),
                          HostConfig=dict(AutoRemove=False))
            starting = 'run' in args or 'start' in args
            if 'run' in args:
                request(listener, 'POST', '/v1.52/containers/create', b'201 Created',
                        json.dumps(dict(Id=ID)).encode())
            else:
                request(listener, 'GET', '/v1.52/containers/demo/json', b'200 OK',
                        json.dumps(config).encode())
            with ExitStack() as stack:
                stream = stack.enter_context(request(
                    listener, 'POST', PREFIX + '/attach?stream=1&stdout=1&stderr=1',
                    b'101 UPGRADED', hold=True))
                condition = 'next-exit' if starting else 'not-running'
                waiter = stack.enter_context(request(
                    listener, 'POST', PREFIX + '/wait?condition=' + condition,
                    b'200 OK', hold=True))
                if starting:
                    status = b'304 Not Modified' if args[:2] == ['container', 'start'] else b'204 No Content'
                    request(listener, 'POST', PREFIX + '/start', status)
                if tty:
                    request(listener, 'POST', PREFIX + '/resize?h=24&w=80', b'200 OK')
                yield child, stream, waiter
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def exercise(wick, home, listener):
    for args in (['attach', 'demo'],
                 ['container', 'attach', '--no-stdin', '--sig-proxy', 'demo'],
                 ['container', 'attach', '--sig-proxy=false', 'demo', '--sig-proxy=true'],
                 ['attach', '--no-stdin', '--sig-proxy', 'demo'],
                 ['run', '--pull=never', 'alpine'],
                 ['container', 'run', '--pull=never', '--sig-proxy=true', 'alpine'],
                 ['start', '-a', 'demo'],
                 ['container', 'start', '--attach', 'demo']):
        with attached(wick, home, listener, args) as (child, stream, waiter):
            for ignored in (signal.SIGCHLD, signal.SIGPIPE, signal.SIGURG):
                child.send_signal(ignored)
            assert not select.select([listener], [], [], .1)[0]
            for sig, status in ((signal.SIGINT, b'204 No Content'),
                                (signal.SIGUSR1, b'409 Conflict'),
                                (signal.SIGUSR2, b'204 No Content'),
                                (signal.SIGTRAP, b'204 No Content'),
                                (signal.SIGTERM, b'204 No Content')):
                child.send_signal(sig)
                request(listener, 'POST', PREFIX + '/kill?signal=' + sig.name[3:], status)
                assert child.poll() is None
            stream.sendall(struct.pack('>B3xI', 1, 3) + b'out')
            stream.shutdown(socket.SHUT_WR)
            # The proxy remains active while waiting for the container exit status.
            child.send_signal(signal.SIGHUP)
            request(listener, 'POST', PREFIX + '/kill?signal=HUP', b'204 No Content')
            waiter.sendall(b'{"StatusCode":7}')
            waiter.shutdown(socket.SHUT_WR)
            assert child.wait(timeout=5) == 7
            assert child.stdout.read() == b'out'
            stderr = child.stderr.read()
            assert stderr in (b'', b'debug: attach signal forwarding failed: RequestRejected\n'), stderr
            assert stream.recv(1) == b'' and waiter.recv(1) == b''

    for args, tty in ((['attach', '--sig-proxy=false', 'demo'], False),
                      (['container', 'attach', '--sig-proxy', 'demo', '--sig-proxy=false'], False),
                      (['attach', '--sig-proxy=true', 'demo'], True),
                      (['run', '--pull=never', '--sig-proxy=false', 'alpine'], False),
                      (['container', 'run', '--pull=never', '--sig-proxy=true',
                        '--sig-proxy=false', 'alpine'], False)):
        with attached(wick, home, listener, args, tty) as (child, stream, waiter):
            child.send_signal(signal.SIGTERM)
            assert child.wait(timeout=5) == -signal.SIGTERM
            assert not select.select([listener], [], [], 0)[0]
            assert stream.recv(1) == b'' and waiter.recv(1) == b''

    env = dict(HOME=str(home), DOCKER_HOST=f'unix://{home}/sock')
    # A rejected upgrade must retire the proxy without waiting for a signal.
    with subprocess.Popen([wick, 'attach', 'demo'], env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            config = dict(Id=ID, Config=dict(Tty=False, OpenStdin=False),
                          HostConfig=dict(AutoRemove=False))
            request(listener, 'GET', '/v1.52/containers/demo/json', b'200 OK',
                    json.dumps(config).encode())
            request(listener, 'POST', PREFIX + '/attach?stream=1&stdout=1&stderr=1',
                    b'409 Conflict')
            assert child.wait(timeout=5) != 0
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)

    result = subprocess.run([wick, 'attach', '--sig-proxy=maybe', 'demo'], env=env,
                            capture_output=True, timeout=5)
    assert result.returncode != 0
    assert not select.select([listener], [], [], 0)[0]


if __name__ == '__main__':
    wick = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
        home = Path(directory)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(home / 'sock'))
            listener.listen()
            listener.settimeout(5)
            exercise(wick, home, listener)
    print('Verified attach signal proxy defaults, overrides, TTY exclusion and exit status')
