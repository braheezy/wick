"""Explicit Wick routes and accepted flag names. Missing entries fail closed."""

# A handler accepts at least one form. Values and combinations remain policy.
COMPOSE = {
    "global": "dry-run env-file file parallel profile progress project-name",
    "build": "build-arg builder check dry-run no-cache print progress pull with-dependencies",
    "config": "dry-run format images networks no-env-resolution output profiles quiet services volumes",
    "down": "dry-run remove-orphans rmi timeout volumes",
    "exec": "env index no-tty user workdir",
    "logs": "follow index no-color no-log-prefix since tail timestamps",
    "ps": "all filter format quiet services status",
    "pull": "dry-run ignore-buildable ignore-pull-failures include-deps policy quiet",
    "restart": "dry-run timeout",
    "run": "build cap-add cap-drop entrypoint env env-from-file label name no-deps no-recreate no-tty publish pull rm service-ports user volume workdir",
    "start": "dry-run wait",
    "stop": "dry-run timeout",
    "up": ("build detach dry-run force-recreate no-build no-deps no-recreate "
           "no-color no-log-prefix pull remove-orphans renew-anon-volumes scale timeout timestamps wait wait-timeout watch"),
    "version": "dry-run format short",
    "watch": "dry-run no-up prune quiet",
}


PROCESS = "env env-file interactive tty user workdir"
CREATE = PROCESS + " add-host memory cpus pids-limit hostname ip cap-add cap-drop stop-signal entrypoint label label-file name net network pid platform privileged publish pull read-only restart rm tmpfs volume mount"
LIST = "all filter format no-trunc quiet"
DOCKER = {
    "attach": "no-stdin",
    "build": "",  # Buildx handles its extended grammar.
    "context": "",
    "context create": "description docker",
    "context inspect": "",
    "context ls": "",
    "context rm": "",
    "context show": "",
    "context use": "",
    "cp": "",
    "create": CREATE,
    "diff": "",
    "events": "",
    "exec": PROCESS + " detach",
    "export": "output",
    "history": "format",
    "images": LIST + " digests",
    "info": "format",
    "inspect": "format type",
    "kill": "signal",
    "load": "input",
    "login": "password password-stdin username",
    "logout": "",
    "logs": "follow since tail timestamps until",
    "pause": "",
    "port": "",
    "ps": LIST + " last",
    "pull": "platform quiet",
    "rename": "",
    "restart": "signal time timeout",
    "rm": "force",
    "rmi": "force",
    "run": CREATE + " cidfile detach",
    "save": "output",
    "start": "attach interactive",
    "stats": "format no-stream",
    "stop": "signal time timeout",
    "tag": "",
    "top": "",
    "unpause": "",
    "version": "format",
    "wait": "",
    "container prune": "filter force",
    "image prune": "all filter force",
    "network prune": "filter force",
    "system df": "format verbose",
    "system prune": "all filter force volumes",
    "volume prune": "all filter force",
}
for group in ("container", "image", "network", "volume"):
    DOCKER[group + " inspect"] = "format"
for group in ("network", "volume"):
    DOCKER[group + " create"] = "driver label"
    DOCKER[group + " ls"] = "filter format quiet"
    DOCKER[group + " rm"] = "force"

DOCKER["network create"] += " subnet gateway"
DOCKER["network ls"] += " no-trunc"

# Equivalent entry points use a single handler and flag policy.
REDIRECT = {"container ls": "ps", "image ls": "images", "image rm": "rmi",
            "system info": "info", "system events": "events"}
for group, commands in {
    "container": ("attach cp create diff exec export kill logs pause port rename "
                  "restart rm run start stats stop top unpause wait"),
    "image": "build history load pull save tag",
}.items():
    for name in commands.split():
        REDIRECT[group + " " + name] = name


def route(name, compose):
    if compose:
        return name if name in COMPOSE else "unsupported"
    target = REDIRECT.get(name, name)
    if target not in DOCKER:
        return "unsupported"
    if target.split()[0] in ("context", "login", "logout"):
        return "offline"
    return "build" if target == "build" else "engine"
