"""Reference navigation and command coverage based on Wick's local inventories."""
from dataclasses import dataclass
from html import escape
from pathlib import Path
from string import Template
import json
import re

from generate import extensions, tree

SITE = Path(__file__).resolve().parent
DOCKER = "https://docs.docker.com/reference/"
CLI = DOCKER + "cli/docker/compose/"
FILE = DOCKER + "compose-file/"


@dataclass(frozen=True)
class Topic:
    title: str
    group: str
    label: str
    description: str
    usage: str = ""
    upstream: str = ""
    compose_command: str = ""

    @property
    def parent(self):
        return "compose" if self.group == "Compose file" else "cli"


ROOT_TOPIC = Topic("Wick CLI reference", "Other commands", "Overview", "")

ENGINE = {
    "autostart": ("Control startup at login", "on|off"),
    "config": ("View or change VM defaults", "[OPTIONS]"),
    "doctor": ("Check the installation", ""),
    "logs": ("Read engine logs", ""),
    "provision": ("Provision a builder disk", "DISK [--archive FILE] [--gib N | --add-amd64-emulator]"),
    "restart": ("Restart the engine", "[--project-ro DIR | --project-rw DIR]"),
    "socket": ("Print the Docker socket address", ""),
    "start": ("Start the engine", "[--project-ro DIR | --project-rw DIR]"),
    "status": ("Show engine and builder status", ""),
    "stop": ("Shut down the engine", ""),
}

# Shared commands point to upstream semantics; the options table reflects the
# current Wick parser and pinned Compose inventory. Usage follows Wick help.
COMPOSE = {
    "alpha generate": ("Generate a Compose file from selected containers", "[OPTIONS] CONTAINER..."),
    "alpha viz": ("Render a Graphviz dependency graph", "[OPTIONS] [SERVICE...]"),
    "alpha": ("Experimental commands", "COMMAND [OPTIONS]"),
    "attach": ("Attach to a running service replica", "[OPTIONS] SERVICE"),
    "bridge convert": ("Transform a Compose project in an isolated container", "[OPTIONS]"),
    "bridge transformations create": ("Create a transformation from image templates", "[-f IMAGE] PATH"),
    "bridge transformations list": ("List transformation images", "[--format table|json] [-q]"),
    "bridge transformations": ("Manage transformation images", "COMMAND [OPTIONS]"),
    "bridge": ("Compose model transformations", "COMMAND [OPTIONS]"),
    "build": ("Build service images", "[OPTIONS] [SERVICE...]"),
    "cat": ("Display Compose source", "[-p | --no-page] [FILE]"),
    "commit": ("Save a service container as a local image", "[OPTIONS] SERVICE [REPOSITORY[:TAG]]"),
    "config": ("Validate or render a project", "[OPTIONS]"),
    "cp": ("Copy files between a service and the host", "[OPTIONS] SERVICE:PATH LOCAL | LOCAL SERVICE:PATH"),
    "create": ("Create service containers without starting them", "[OPTIONS] [SERVICE...]"),
    "docker-cli-plugin-hooks": ("Handle Docker CLI plugin hook notifications", ""),
    "down": ("Stop and remove services", "[OPTIONS] [SERVICE...]"),
    "events": ("Stream project container events", "[OPTIONS] [SERVICE...]"),
    "exec": ("Run a command in a service", "[OPTIONS] SERVICE COMMAND..."),
    "export": ("Export a service container filesystem as tar", "[OPTIONS] SERVICE"),
    "images": ("List images used by service containers", "[OPTIONS] [SERVICE...]"),
    "kill": ("Send a signal to running services", "[OPTIONS] [SERVICE...]"),
    "logs": ("Read service output", "[OPTIONS] [SERVICE...]"),
    "ls": ("List Compose projects", "[OPTIONS]"),
    "pause": ("Pause running services", "[OPTIONS] [SERVICE...]"),
    "plan": ("Preview startup", "[OPTIONS] [SERVICE...]"),
    "port": ("Show published service ports", "[OPTIONS] SERVICE [PRIVATE_PORT]"),
    "ps": ("List service containers", "[OPTIONS] [SERVICE...]"),
    "publish": ("Publish Compose files as an OCI artifact", "[OPTIONS] REPOSITORY[:TAG]"),
    "pull": ("Pull service images", "[OPTIONS] [SERVICE...]"),
    "push": ("Push built service images", "[OPTIONS] [SERVICE...]"),
    "restart": ("Restart services", "[OPTIONS] [SERVICE...]"),
    "rm": ("Remove stopped service containers", "[OPTIONS] [SERVICE...]"),
    "run": ("Run a one-off container", "(--rm | -d [--rm]) [OPTIONS] SERVICE [COMMAND...]"),
    "scale": ("Set service replica counts", "[OPTIONS] SERVICE=REPLICAS..."),
    "start": ("Start existing containers", "[SERVICE...]"),
    "stats": ("Show service resource usage", "[OPTIONS] [SERVICE...]"),
    "stop": ("Stop services", "[OPTIONS] [SERVICE...]"),
    "top": ("Display running service processes", "[OPTIONS] [SERVICE...]"),
    "unpause": ("Resume paused services", "[OPTIONS] [SERVICE...]"),
    "up": ("Create and start services", "[OPTIONS] [SERVICE...]"),
    "version": ("Show the Compose version", "[OPTIONS]"),
    "volumes": ("List project volumes", "[OPTIONS] [SERVICE...]"),
    "wait": ("Wait for service containers to exit", "[OPTIONS] [SERVICE...]"),
    "watch": ("Watch files and update services", "[OPTIONS] [SERVICE...]"),
}


def compose_slug(command):
    return "cli-compose" if command == "global" else "cli-compose-" + command.replace(" ", "-")


def pages(data):
    topics = {}
    for command, (description, arguments) in ENGINE.items():
        title = f"wick engine {command}"
        topics["cli-engine-" + command] = Topic(title, "Engine", command, description,
                                                 (title + " " + arguments).strip())
    topics["cli-docker-setup"] = Topic("wick docker setup", "Docker", "setup",
                                       "Create the Wick Docker context", "wick docker setup")
    topics["cli-compose"] = Topic("wick compose", "Compose", "Overview", "Project options",
                                   "wick compose [OPTIONS] COMMAND", CLI, "global")
    # Only commands with a handler get a page. The full inventory remains searchable.
    commands = data["compose"]["commands"]
    for command in sorted(set(COMPOSE) | {name for name, row in commands.items()
                                          if row["handler"] != "unsupported" and name != "global"}):
        if command not in COMPOSE:
            raise ValueError(f"Add usage for new Compose command: {command}")
        description, arguments = COMPOSE[command]
        title = "wick compose " + command
        upstream = CLI + command.replace(" ", "/") + "/" if command in commands else ""
        topics[compose_slug(command)] = Topic(title, "Compose", command, description,
                                                  (title + " " + arguments).strip(), upstream, command)
    topics.update({
        "cli-run": Topic("wick run", "Other commands", "run", "Runtime secrets",
                         "wick run [OPTIONS] IMAGE [COMMAND...]",
                         DOCKER + "cli/docker/container/run/"),
        "cli-builder-profiles": Topic("Builder profiles", "Other commands", "buildx",
                                      "Wick’s shared BuildKit worker",
                                      upstream=DOCKER + "cli/docker/buildx/"),
        "cli-color": Topic("Global options", "Other commands", "Global options", "Terminal colors",
                           "wick [--color WHEN] COMMAND [OPTIONS]"),
        "cli-environment": Topic("Environment variables", "Other commands", "Environment variables",
                                 "Environment variables read by Wick"),
        "compose-file": Topic("Compose file reference", "Compose file", "Overview",
                              "Top-level elements and service attributes", upstream=FILE),
        "compose-services": Topic("Services", "Compose file", "Services", "Service attributes",
                                  upstream=FILE + "services/"),
        "compose-networks": Topic("Networks", "Compose file", "Networks", "Network declarations",
                                  upstream=FILE + "networks/"),
        "compose-volumes": Topic("Volumes", "Compose file", "Volumes", "Named volumes",
                                 upstream=FILE + "volumes/"),
        "compose-secrets": Topic("Secrets", "Compose file", "Secrets", "Top-level secret sources",
                                 upstream=FILE + "secrets/"),
        "compose-include": Topic("Include", "Compose file", "Include", "Include local projects",
                                 upstream=FILE + "include/"),
        "compose-secret-env": Topic("x-wick-secret-env", "Compose file", "x-wick-secret-env",
                                    "Deliver runtime secrets through environment variables"),
    })
    return topics


def navigation(current, topics, parent):
    groups = ("Compose file",) if parent == "compose" else ("Engine", "Docker", "Compose", "Other commands")
    parts = ['<div class="reference-nav" role="group" aria-label="Reference navigation">']
    for group in groups:
        entries = sorted(((slug, topic) for slug, topic in topics.items() if topic.group == group),
                         key=lambda pair: (pair[1].label != "Overview", pair[1].label.casefold()))
        current_group = topics[current].group if current in topics else groups[0]
        opened = " open" if group == current_group else ""
        parts.append(f'<details class="manual-group"{opened}><summary>{escape(group)}</summary><ul>')
        for slug, topic in entries:
            marker = ' aria-current="location"' if current == slug else ""
            parts.append(f'<li><a href="{slug}.html"{marker}>{escape(topic.label)}</a>')
            if current == slug == "compose-services":
                source = (SITE / "reference/compose-services.html").read_text()
                anchors = re.findall(r'<h2 id="([^"]+)"', source)
                parts.append('<ul class="field-links">')
                parts.append('<li><a href="#attributes">All attributes</a></li>')
                for anchor in anchors:
                    parts.append(f'<li><a href="#{escape(anchor)}">{escape(anchor)}</a></li>')
                parts.append("</ul>")
            parts.append("</li>")
        parts.append("</ul></details>")
    if parent == "cli":
        parts.append('<a href="compose-file.html">Compose file reference</a>')
    else:
        parts.append('<a href="cli-compose.html">Compose CLI reference</a>')
    parts.append("</div>")
    return "\n".join(parts)


def option_table(command, raw, rows):
    """Show flags in this command's scope, including Wick's parser extensions."""
    if command in ("cat", "plan"):
        return ""
    key = "docker compose" if command == "global" else "docker compose " + command
    original = raw[key]["flags"]
    row = rows[command]
    # Standard options have a separate compatibility table. Wick-specific
    # options are described above it, and inherited flags on the overview.
    flags = set(original)
    flags -= {"preview", "help"}  # Developer preview and universal help.
    if not flags:
        return ""
    body = []
    for flag in sorted(flags):
        short = row["flags"][flag]["short"]
        name = (f"-{short}, " if short else "") + "--" + flag
        state = "Accepted" if flag in row["handled"] else "Unsupported"
        body.append(f'<tr><th scope="row"><code>{escape(name)}</code></th><td>{state}</td></tr>')
    link = '<p>Project options are listed under <a href="cli-compose.html">wick compose</a>.</p>' if command != "global" else ""
    return ('<h2 id="options">Option compatibility</h2>'
            '<p>Accepted options work in at least one form. The upstream reference documents their standard behavior.</p>'
            '<table class="options"><thead><tr><th scope="col">Option</th>'
            '<th scope="col">Wick</th></tr></thead><tbody>'
            + "".join(body) + "</tbody></table>" + link)


def prepare(data):
    topics = pages(data)
    directory, rows = tree(True)
    raw = json.loads((directory / "commands.json").read_text())
    extensions(rows, True)
    options = {slug: option_table(topic.compose_command, raw, rows)
               for slug, topic in topics.items() if topic.compose_command}
    # The homepage flag search also includes extensions omitted from the
    # upstream compatibility scores.
    extra = {"cat": {"file", "page", "no-page"}}
    baseline = data["compose"]["commands"]
    for command in COMPOSE.keys() & rows.keys():
        standard = baseline.get(command, {"accepted": [], "unsupported": []})
        flags = rows[command]["handled"] - set(standard["accepted"]) - set(standard["unsupported"])
        flags -= {"preview", "help"}
        if flags:
            extra[command] = flags
    return topics, options, extra


def render(slug, topic, content, options):
    syntax = f'<h2 id="usage">Usage</h2><pre class="syntax">{escape(topic.usage)}</pre>' if topic.usage else ""
    upstream = f'<p class="upstream"><a href="{escape(topic.upstream)}">Upstream reference</a></p>' if topic.upstream else ""
    return Template((SITE / "reference-layout.html").read_text()).substitute(
        title=escape(topic.title),
        description=f'<p class="manual-description">{escape(topic.description)}</p>' if topic.description else "",
        usage=syntax,
        content=content, options=options.get(slug, ""), upstream=upstream)


def field_table(model, scope, anchors):
    """List every field from the compatibility inventory and link to local details."""
    rows = []
    locations = {"include": "compose-include.html", "networks": "compose-networks.html",
                 "services": "compose-services.html", "secrets": "compose-secrets.html",
                 "volumes": "compose-volumes.html"}
    for name, status in sorted(model[scope].items()):
        if scope == "project" and name in locations:
            href = locations[name]
        elif name in anchors:
            href = "#" + name
        elif scope == "service":
            href = service_url(model, name)
        else:
            href = FILE
        note = model["limitations"].get(name, "") if scope == "service" else ""
        rows.append(f'<tr><th scope="row"><a href="{escape(href)}"><code>{escape(name)}</code></a></th>'
                    f'<td>{status.capitalize()}</td><td>{escape(note)}</td></tr>')
    if scope == "service":
        rows.append('<tr><th scope="row"><a href="compose-secret-env.html"><code>x-wick-secret-env</code></a></th>'
                    '<td>Wick extension</td><td>Environment variable delivery for runtime secrets.</td></tr>')
    return ('<table class="options field-table"><thead><tr><th scope="col">Attribute</th>'
            '<th scope="col">Support</th><th scope="col">Limits</th></tr></thead><tbody>'
            + "".join(rows) + "</tbody></table>")


def service_url(model, name):
    for definition, page in (("container_spec", "container-spec"), ("workload_spec", "workload-spec")):
        if f"/$defs/{definition}/properties/{name}" in model["fields"]:
            return FILE + page + "/#" + name
    return FILE + "services/#" + name
