"""Verify native exec privilege routing against a disposable Engine socket."""
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

from docker_exec_detach_keys_test import CREATE, ID, PREFIX, request

wick = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
    home = Path(directory)
    env = dict(PATH=os.environ['PATH'], HOME=directory, DOCKER_HOST=f'unix://{home}/sock')
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(home / 'sock'))
        listener.listen()
        listener.settimeout(5)
        for command, flags, privileged in (
            (['container', 'exec'], [], False),
            (['container', 'exec'], ['--privileged'], True),
            (['exec'], ['--privileged=true'], True),
            (['container', 'exec'], ['--privileged=false'], False),
            (['exec'], ['--privileged', '--privileged=false'], False),
            (['container', 'exec'], ['--privileged=false', '--privileged'], True),
        ):
            with subprocess.Popen([wick, *command, *flags, 'demo', 'echo', '--privileged'],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                try:
                    body = request(listener, 'POST', CREATE, b'201 Created',
                                   json.dumps(dict(Id=ID)).encode())
                    assert body['Privileged'] is privileged, body
                    assert body['Cmd'] == ['echo', '--privileged'], body
                    request(listener, 'POST', PREFIX + '/start', b'101 UPGRADED')
                    request(listener, 'GET', PREFIX + '/json', b'200 OK',
                            b'{"Running":false,"ExitCode":7}')
                    assert child.wait(timeout=5) == 7, child.communicate()
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait(timeout=5)
        # An Engine policy rejection must stop before ExecStart.
        with subprocess.Popen([wick, 'container', 'exec', '--privileged', 'demo', 'true'],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                body = request(listener, 'POST', CREATE, b'400 Bad Request',
                               b'{"message":"unsupported privileged exec"}')
                assert body['Privileged'] is True, body
                assert child.wait(timeout=5) != 0, child.communicate()
                assert b'RequestRejected' in child.stderr.read()
                assert not select.select([listener], [], [], 0)[0]
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)
        # Detached execution carries the same privilege request without attachments.
        with subprocess.Popen([wick, 'container', 'exec', '-d', '--privileged', 'demo', 'true'],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                body = request(listener, 'POST', CREATE, b'201 Created',
                               json.dumps(dict(Id=ID)).encode())
                assert body['Privileged'] is True, body
                assert not body['AttachStdout'] and not body['AttachStderr'], body
                start = request(listener, 'POST', PREFIX + '/start', b'200 OK')
                assert start['Detach'] is True, start
                assert child.wait(timeout=5) == 0, child.communicate()
                assert not select.select([listener], [], [], 0)[0]
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)
        result = subprocess.run([wick, 'container', 'exec', '--privileged=invalid', 'demo', 'true'],
                                env=env, capture_output=True, timeout=5)
        assert result.returncode != 0, result
        assert not select.select([listener], [], [], 0)[0]
print('Verified Docker exec privileged flag routing, precedence and validation')
