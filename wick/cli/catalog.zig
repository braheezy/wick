const Str = []const u8;
pub const Row = struct { name: Str, summary: Str, syntax: Str = "" };
pub const root = [_]Row{
    .{ .name = "Common commands", .summary = "" },
    .{ .name = "run", .summary = "Run a command in a new container", .syntax = "[OPTIONS] IMAGE [COMMAND...]" },
    .{ .name = "ps", .summary = "List containers" },
    .{ .name = "exec", .summary = "Run a command in a running container", .syntax = "[-i] [-u USER[:GROUP]] [-e KEY=VALUE] [-w DIR] CONTAINER COMMAND..." },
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
    .{ .name = "status", .summary = "Check whether the engine is running" },
    .{ .name = "logs", .summary = "Read engine logs" },
    .{ .name = "doctor", .summary = "Check the installation" },
    .{ .name = "socket", .summary = "Print the Docker socket address" },
    .{ .name = "config", .summary = "View or change VM defaults", .syntax = "[--cpus 1..4] [--memory 2G|4G|8G] [--idle-seconds N]" },
    .{ .name = "autostart", .summary = "Control startup at macOS login", .syntax = "on|off" },
};
pub const compose = [_]Row{
    .{ .name = "Project", .summary = "" },
    .{ .name = "config", .summary = "Validate or render the project", .syntax = "[--no-env-resolution] [--format json | --services | --images | --profiles | -q]" },
    .{ .name = "plan", .summary = "Preview startup", .syntax = "[SERVICE...]" },
    .{ .name = "build", .summary = "Build service images", .syntax = "[--builder NAME] [--with-dependencies] [--print] [--pull] [--no-cache] [--build-arg KEY=VALUE] [SERVICE...]" },
    .{ .name = "Lifecycle", .summary = "" },
    .{ .name = "up", .summary = "Create and start services", .syntax = "[OPTIONS] [SERVICE...]" },
    .{ .name = "start", .summary = "Start existing containers", .syntax = "[SERVICE...]" },
    .{ .name = "stop", .summary = "Stop services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "restart", .summary = "Restart services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "down", .summary = "Stop and remove services", .syntax = "[-t SECONDS] [SERVICE...]" },
    .{ .name = "Inspect and run", .summary = "" },
    .{ .name = "ps", .summary = "List service containers", .syntax = "[-a] [-q | --services | --format json] [--status STATE] [SERVICE...]" },
    .{ .name = "logs", .summary = "Read service output", .syntax = "[-f] [-t] [--tail N] [--index N] [--no-log-prefix] [SERVICE...]" },
    .{ .name = "exec", .summary = "Run a command in a service", .syntax = "[-T] [-u USER[:GROUP]] [--index N] [-e KEY=VALUE] [-w DIR] SERVICE COMMAND..." },
    .{ .name = "run", .summary = "Run a one-off container", .syntax = "--rm [-T] [--no-deps] [-e KEY=VALUE] [-w DIR] SERVICE [COMMAND...]" },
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
    .{ .name = "build", .summary = "Build with explicit output options", .syntax = "[OPTIONS] PATH" },
    .{ .name = "bake", .summary = "Build targets from HCL, JSON or Compose", .syntax = "[-f FILE] [--set KEY=VALUE] [--print] [TARGET...]" },
    .{ .name = "version", .summary = "Show the Buildx version" },
    .{ .name = "imagetools", .summary = "Inspect or create registry manifests", .syntax = "inspect|create [OPTIONS] IMAGE..." },
};
pub const docker = [_]Row{ .{ .name = "Commands", .summary = "" }, .{ .name = "setup", .summary = "Create the Wick Docker context" } };
