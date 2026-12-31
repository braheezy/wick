const Str = []const u8;
pub const Row = struct { name: Str, summary: Str, syntax: Str = "" };
pub const root = [_]Row{
    .{ .name = "Common commands", .summary = "" },
    .{ .name = "run", .summary = "Run a command in a new container", .syntax = "[OPTIONS] IMAGE [COMMAND...]" },
    .{ .name = "ps", .summary = "List containers" },
    .{ .name = "exec", .summary = "Run a command in a running container", .syntax = "[-it] [-u USER[:GROUP]] [-e KEY=VALUE] [-w DIR] CONTAINER COMMAND..." },
    .{ .name = "logs", .summary = "Read container output", .syntax = "[-f] [-t] [--tail N] [--since TIME] [--until TIME] CONTAINER" },
    .{ .name = "compose", .summary = "Manage a multi-service project", .syntax = "[OPTIONS] COMMAND" },
    .{ .name = "build", .summary = "Build and load a local image", .syntax = "[OPTIONS] PATH" },
    .{ .name = "Images and builds", .summary = "" },
    .{ .name = "images", .summary = "List local images" },
    .{ .name = "pull", .summary = "Download an image" },
    .{ .name = "login", .summary = "Sign in to a registry" },
    .{ .name = "logout", .summary = "Remove registry credentials" },
    .{ .name = "buildx", .summary = "Build images and evaluate Bake files", .syntax = "COMMAND" },
    .{ .name = "Local environment", .summary = "" },
    .{ .name = "network", .summary = "Manage the shared IPv4 bridge", .syntax = "COMMAND" },
    .{ .name = "engine", .summary = "Manage the local virtual machine", .syntax = "COMMAND" },
    .{ .name = "docker", .summary = "Connect Docker tools to Wick", .syntax = "setup" },
    .{ .name = "context", .summary = "Manage Docker contexts" },
    .{ .name = "info", .summary = "Show engine information" },
    .{ .name = "version", .summary = "Show client and engine versions" },
};
pub const network = [_]Row{
    .{ .name = "Commands", .summary = "" },
    .{ .name = "create", .summary = "Reserve the VM's shared bridge", .syntax = "[--label KEY=VALUE] NAME" },
    .{ .name = "inspect", .summary = "Show the bridge and running members", .syntax = "[--format TEMPLATE] NETWORK" },
    .{ .name = "ls", .summary = "List reserved networks", .syntax = "[--filter FILTER] [--format TEMPLATE]" },
    .{ .name = "rm", .summary = "Remove an unused network", .syntax = "NETWORK" },
};
pub const engine = [_]Row{
    .{ .name = "Commands", .summary = "" },
    .{ .name = "start", .summary = "Start the local engine", .syntax = "[--project-ro DIR | --project-rw DIR]" },
    .{ .name = "restart", .summary = "Restart the engine", .syntax = "[--project-ro DIR | --project-rw DIR]" },
    .{ .name = "stop", .summary = "Shut down the engine" },
    .{ .name = "status", .summary = "Show engine and builder state, socket and VM settings" },
    .{ .name = "logs", .summary = "Read engine logs" },
    .{ .name = "doctor", .summary = "Check the installation" },
    .{ .name = "socket", .summary = "Print the Docker socket address" },
    .{ .name = "config", .summary = "View or change VM defaults", .syntax = "[--cpus 1..4] [--memory 2G|4G|8G] [--idle-seconds N]" },
    .{
        .name = "provision",
        .summary = "Create a builder disk or add AMD64 build support",
        .syntax = "DISK [--archive FILE] [--gib N] [--with-git | --git-packages DIR] [--add-amd64-emulator]",
    },
    .{ .name = "autostart", .summary = "Control startup at macOS login", .syntax = "on|off" },
};
pub const bridge = [_]Row{
    .{ .name = "convert", .summary = "Transform a Compose project in an isolated container", .syntax = "[OPTIONS]" },
    .{ .name = "transformations", .summary = "Manage transformation images", .syntax = "COMMAND [OPTIONS]" },
};
pub const transformations = [_]Row{
    .{ .name = "create", .summary = "Create a transformation from image templates", .syntax = "[-f IMAGE] PATH" },
    .{ .name = "list", .summary = "List transformation images", .syntax = "[--format table|json] [-q]" },
    .{ .name = "ls", .summary = "Alias for list", .syntax = "[--format table|json] [-q]" },
};

pub const alpha = [_]Row{
    .{ .name = "generate", .summary = "Generate a Compose file from selected containers", .syntax = "[OPTIONS] CONTAINER..." },
    .{ .name = "viz", .summary = "Render a Graphviz dependency graph", .syntax = "[OPTIONS] [SERVICE...]" },
};

pub const compose = [_]Row{
    .{ .name = "docker-cli-plugin-hooks", .summary = "Handle Docker CLI plugin hook notifications" },
    .{ .name = "bridge", .summary = "Compose model transformations", .syntax = "COMMAND [OPTIONS]" },
    .{ .name = "alpha", .summary = "Experimental commands", .syntax = "COMMAND [OPTIONS]" },
    .{ .name = "Project", .summary = "" },
    .{ .name = "version", .summary = "Show Wick Compose version without starting the engine", .syntax = "[--short] [-f pretty|json]" },
    .{ .name = "publish", .summary = "Publish Compose files as an OCI artifact", .syntax = "[OPTIONS] REPOSITORY[:TAG]" },
    .{ .name = "push", .summary = "Push built service images", .syntax = "[--include-deps] [--ignore-missing] [-q] [SERVICE...]" },
    .{ .name = "pull", .summary = "Pull service images without starting containers", .syntax = "[--include-deps] [--ignore-buildable] [--ignore-pull-failures] [--policy missing|always] [-q] [SERVICE...]" },
    .{ .name = "cat", .summary = "Show Compose source with terminal highlighting", .syntax = "[-p | --no-page] [FILE]" },
    .{ .name = "config", .summary = "Validate or render the project", .syntax = "[--no-env-resolution] [--no-path-resolution] [--resolve-image-digests] [--lock-image-digests] [-o FILE] [--format json|yaml | --services | --images | --profiles | --environment | -q]" },
    .{ .name = "plan", .summary = "Preview startup", .syntax = "[--offline] [--format text|json] [SERVICE...]" },
    .{
        .name = "build",
        .summary = "Build service images",
        .syntax = "[--builder NAME] [--with-dependencies] [--check] [--print] " ++
            "[--pull] [--no-cache] [--build-arg KEY=VALUE] [--memory SIZE] " ++
            "[--ssh default|ID=PATH] [--sbom VALUE] [--provenance VALUE] " ++
            "[--push] [SERVICE...]",
    },
    .{ .name = "Lifecycle", .summary = "" },
    .{ .name = "watch", .summary = "Watch local files and update running services", .syntax = "[--no-up] [--quiet] [--prune] [SERVICE...]" },
    .{ .name = "create", .summary = "Create service containers without starting them", .syntax = "[OPTIONS] [SERVICE...]" },
    .{ .name = "ls", .summary = "List Compose projects", .syntax = "[-a] [-q] [--filter name=PATTERN] [--format table|json]" },
    .{ .name = "volumes", .summary = "List project volumes", .syntax = "[-q] [--format FORMAT] [SERVICE...]" },
    .{ .name = "pause", .summary = "Pause running services", .syntax = "[--dry-run] [SERVICE...]" },
    .{ .name = "unpause", .summary = "Resume paused services", .syntax = "[--dry-run] [SERVICE...]" },
    .{ .name = "kill", .summary = "Send a signal to running services", .syntax = "[--dry-run] [-s SIGNAL] [--remove-orphans] [SERVICE...]" },
    .{ .name = "rm", .summary = "Remove stopped service containers", .syntax = "[--dry-run] [-f] [-s] [-v] [SERVICE...]" },
    .{ .name = "wait", .summary = "Wait for service containers to exit", .syntax = "[--dry-run] [--down-project] [SERVICE...]" },
    .{ .name = "top", .summary = "Display running service processes", .syntax = "[--dry-run] [SERVICE...]" },
    .{ .name = "commit", .summary = "Save a service container as a local image", .syntax = "[OPTIONS] SERVICE [REPOSITORY[:TAG]]" },
    .{ .name = "export", .summary = "Export a service container filesystem as tar", .syntax = "[OPTIONS] SERVICE" },
    .{ .name = "cp", .summary = "Copy files between a service and the host", .syntax = "[OPTIONS] SERVICE:PATH LOCAL | LOCAL SERVICE:PATH" },
    .{ .name = "stats", .summary = "Show service resource usage", .syntax = "[OPTIONS] [SERVICE...]" },
    .{ .name = "events", .summary = "Stream project container events", .syntax = "[--dry-run] [--json] [--since TIME] [--until TIME] [SERVICE...]" },
    .{ .name = "port", .summary = "Show published service ports", .syntax = "[--dry-run] [--index N] [--protocol tcp|udp] SERVICE [PRIVATE_PORT]" },
    .{ .name = "images", .summary = "List images used by service containers", .syntax = "[--dry-run] [-q | --format table|json] [SERVICE...]" },
    .{ .name = "scale", .summary = "Set service replica counts", .syntax = "[--dry-run] [--no-deps] SERVICE=REPLICAS..." },
    .{ .name = "up", .summary = "Create and start services", .syntax = "[OPTIONS] [SERVICE...]" },
    .{ .name = "start", .summary = "Start existing containers", .syntax = "[SERVICE...]" },
    .{ .name = "stop", .summary = "Stop services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "restart", .summary = "Restart services", .syntax = "[--no-deps] [-t SECONDS] [SERVICE...]" },
    .{ .name = "down", .summary = "Stop and remove services", .syntax = "[-v] [--rmi local|all] [--remove-orphans] [-t SECONDS] [SERVICE...]" },
    .{ .name = "Inspect and run", .summary = "" },
    .{ .name = "attach", .summary = "Attach to a running service replica", .syntax = "[--dry-run] [--index N] [--no-stdin] [--sig-proxy=false] [--detach-keys KEYS] SERVICE" },
    .{ .name = "ps", .summary = "List service containers", .syntax = "[-a] [-q | --services | --format json] [--no-trunc] [--status STATE] [--filter status=STATE] [SERVICE...]" },
    .{ .name = "logs", .summary = "Read service output", .syntax = "[-f] [-t] [--tail N] [--since TIME] [--until TIME] [--index N] [--no-log-prefix] [SERVICE...]" },
    .{ .name = "exec", .summary = "Run a command in a service", .syntax = "[-d] [-T] [-u USER[:GROUP]] [--index N] [-e KEY=VALUE] [-w DIR] SERVICE COMMAND..." },
    .{ .name = "run", .summary = "Run a one-off container", .syntax = "(--rm | -d [--rm]) [OPTIONS] SERVICE [COMMAND...]" },
};
pub const imagetools = [_]Row{
    .{ .name = "Commands", .summary = "" },
    .{ .name = "create", .summary = "Publish an image index from registry sources", .syntax = "[OPTIONS] -t IMAGE SOURCE..." },
    .{ .name = "inspect", .summary = "Read an image manifest or index from a registry", .syntax = "[--raw | --format TEMPLATE] IMAGE" },
};
pub const buildx = [_]Row{
    .{ .name = "Commands", .summary = "" },
    .{ .name = "create", .summary = "Name a builder on Wick’s shared BuildKit VM", .syntax = "[--name] NAME [--driver remote|docker-container] [--use] [--bootstrap]" },
    .{ .name = "inspect", .summary = "Inspect a builder and its worker", .syntax = "[NAME] [--bootstrap]" },
    .{ .name = "ls", .summary = "List builders in Wick’s private Buildx store" },
    .{ .name = "use", .summary = "Select a builder for subsequent builds", .syntax = "NAME" },
    .{ .name = "rm", .summary = "Remove a builder name and retain the shared cache", .syntax = "NAME" },
    .{ .name = "build", .summary = "Build with explicit output options (alias b)", .syntax = "[--sbom VALUE] [--provenance VALUE] [--attest SPEC] [OPTIONS] PATH" },
    .{ .name = "bake", .summary = "Build targets or groups from HCL or JSON (alias f)", .syntax = "[-f FILE] [--builder NAME] [--set TARGET.KEY=VALUE] [--load] [--push] [--print] [--sbom VALUE] [--provenance VALUE] [TARGET...]" },
    .{ .name = "version", .summary = "Show the Buildx version" },
    .{ .name = "imagetools", .summary = "Inspect or create registry manifests", .syntax = "inspect|create [OPTIONS] IMAGE..." },
};
pub const docker = [_]Row{ .{ .name = "Commands", .summary = "" }, .{ .name = "setup", .summary = "Create the Wick Docker context" } };
