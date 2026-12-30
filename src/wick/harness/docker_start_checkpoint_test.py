"""Exercise checkpoint start requests against disposable Unix sockets."""
import json
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

from docker_attach_detach_keys_test import ID, PREFIX, request


def exercise(wick, home, listener):
    env = dict(HOME=home, DOCKER_HOST=f'unix://{home}/sock')
    for args in (('start', '--checkpoint=saved', 'one', 'two'),
                 ('container', 'start', '--checkpoint=saved'),
                 ('container', 'start', '--checkpoint=saved', '--checkpoint-dir=custom',
                  'one', 'two'),
                 ('start', '-a', '--checkpoint-dir=custom', 'one', 'two'),
                 ('start', 'demo', '--checkpoint-dir')):
        result = subprocess.run([wick, *args], env=env, capture_output=True, timeout=5)
        assert result.returncode != 0, result
        assert not select.select([listener], [], [], 0)[0]

    def detached(args, routes, stdout, status=b'204 No Content'):
        with subprocess.Popen([wick, *args], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            try:
                for route in routes:
                    request(listener, 'POST', route, status)
                output, error = child.communicate(timeout=5)
                assert output == stdout, (args, output, error)
                assert (child.returncode == 0) == status.startswith((b'204', b'304')), error
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)

    detached(('container', 'start', 'demo', '--checkpoint', 'a b&x=?/%+'),
             ['/v1.52/containers/demo/start?checkpoint=a%20b%26x%3D%3F%2F%25%2B'], b'')
    detached(('start', '--checkpoint=old', '--checkpoint=new', 'demo'),
             ['/v1.52/containers/demo/start?checkpoint=new'], b'')
    detached(('start', '--checkpoint=old', '--checkpoint=', 'one', 'two'),
             ['/v1.52/containers/one/start', '/v1.52/containers/two/start'], b'one\ntwo\n')
    detached(('start', '--checkpoint=saved', 'demo'),
             ['/v1.52/containers/demo/start?checkpoint=saved'], b'', b'304 Not Modified')
    detached(('start', '--checkpoint=missing', 'demo'),
             ['/v1.52/containers/demo/start?checkpoint=missing'], b'', b'400 Bad Request')

    detached(('container', 'start', '--checkpoint=saved', 'demo',
              '--checkpoint-dir', '/remote/a b&x=?/%+'),
             ['/v1.52/containers/demo/start?checkpoint=saved'
              '&checkpoint-dir=%2Fremote%2Fa%20b%26x%3D%3F%2F%25%2B'], b'')
    detached(('start', '--checkpoint-dir=old', '--checkpoint-dir=new',
              '--checkpoint=saved', 'demo'),
             ['/v1.52/containers/demo/start?checkpoint=saved&checkpoint-dir=new'],
             b'', b'304 Not Modified')
    detached(('start', '--checkpoint=saved', '--checkpoint-dir=custom',
              '--checkpoint-dir=', 'demo'),
             ['/v1.52/containers/demo/start?checkpoint=saved'], b'')
    detached(('start', '--checkpoint-dir=custom', 'one', 'two'),
             ['/v1.52/containers/one/start', '/v1.52/containers/two/start'], b'one\ntwo\n')
    detached(('start', '--checkpoint=saved', '--checkpoint-dir=custom',
              '--checkpoint=', 'demo'),
             ['/v1.52/containers/demo/start'], b'demo\n')
    detached(('start', '--checkpoint=saved', '--checkpoint-dir=custom', 'demo'),
             ['/v1.52/containers/demo/start?checkpoint=saved&checkpoint-dir=custom'],
             b'', b'400 Bad Request')

    for args, action, status in (
            (('start', '-a', '--checkpoint=saved', 'demo'), '?checkpoint=saved',
             b'204 No Content'),
            (('container', 'start', '-i', 'demo', '--checkpoint=saved'), '?checkpoint=saved',
             b'400 Bad Request'),
            (('start', '-a', '--checkpoint=', 'demo'), '', b'204 No Content'),
            (('container', 'start', '-a', '--checkpoint=saved', 'demo',
              '--checkpoint-dir=/remote/a b&x'), '?checkpoint=saved&checkpoint-dir=%2Fremote%2Fa%20b%26x',
             b'204 No Content'),
            (('start', '-i', '--checkpoint-dir=first', 'demo', '--checkpoint-dir=last'),
             '?checkpoint-dir=last', b'204 No Content'),
            (('start', '-a', '--checkpoint-dir=custom', '--checkpoint-dir=', 'demo'),
             '', b'204 No Content'),
            (('container', 'start', '-i', '--checkpoint=saved', '--checkpoint-dir=custom',
              'demo'), '?checkpoint=saved&checkpoint-dir=custom', b'400 Bad Request')):
        with subprocess.Popen([wick, *args],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                config = dict(Id=ID, Config=dict(Tty=False, OpenStdin=False),
                              HostConfig=dict(AutoRemove=False))
                request(listener, 'GET', '/v1.52/containers/demo/json', b'200 OK',
                        json.dumps(config).encode())
                with request(listener, 'POST', PREFIX + '/attach?stream=1&stdout=1&stderr=1',
                             b'101 UPGRADED', hold=True) as stream:
                    with request(listener, 'POST', PREFIX + '/wait?condition=next-exit',
                                 b'200 OK', hold=True) as waiter:
                        request(listener, 'POST', PREFIX + '/start' + action, status)
                        if status.startswith(b'204'):
                            stream.sendall(b'\x01\x00\x00\x00\x00\x00\x00\x03out')
                            stream.shutdown(socket.SHUT_WR)
                            waiter.sendall(b'{"StatusCode":7}')
                            waiter.shutdown(socket.SHUT_WR)
                            output, error = child.communicate(timeout=5)
                            assert (child.returncode, output, error) == (7, b'out', b'')
                        else:
                            output, error = child.communicate(timeout=5)
                            assert child.returncode != 0 and output == b'', error
                            assert stream.recv(1) == b'' and waiter.recv(1) == b''
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)
    assert not select.select([listener], [], [], 0)[0]


if __name__ == '__main__':
    wick = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(dir='/private/tmp') as home:
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(f'{home}/sock')
            listener.listen()
            listener.settimeout(5)
            exercise(wick, home, listener)
    print('Verified detached and attached checkpoint requests and failed-start cleanup')
