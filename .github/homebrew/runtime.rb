
  depends_on arch: :arm64
  depends_on macos: :tahoe
  depends_on "dtc" => :build
  depends_on "docker"
  depends_on "docker-buildx"
  depends_on "e2fsprogs"
  depends_on "libslirp"
  depends_on "python"

  allow_network_access! :build

  resource "zig" do
    url "https://ziglang.org/download/0.17.0/zig-aarch64-macos-0.17.0.tar.xz"
    sha256 "b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a"
  end

  resource "stream" do
    url "@ASSETS@/wick-linux-stream", using: :nounzip
    sha256 "@STREAM@"
  end

  resource "builder" do
    url "@ASSETS@/wick-linux-builder", using: :nounzip
    sha256 "@BUILDER@"
  end

  def install
    resource("zig").stage buildpath/"toolchain"
    system buildpath/"toolchain/zig", "build", "wick-runtime", "wick-builder",
           "--prefix", prefix, "-Doptimize=ReleaseSafe", "-Dwick=true", "-Dtree=true",
           "-Dfs-root=/", "-Dwick-parity=true", "-Dwick-volumes=true", "-Dwick-nat=true"
    resource("stream").stage { pkgshare.install "wick-linux-stream" => "Image" }
    resource("builder").stage { pkgshare.install "wick-linux-builder" => "builder.Image" }
    libexec.install bin/"wick-builder", "wick/harness/builder_disk.py"
  end

  test do
    %w[NOTICE LICENSE.libxev LICENSE.libyaml Image builder.Image].each do |name|
      assert_predicate pkgshare/name, :file?
    end
    %w[wick-engine wick-builder].each do |name|
      system "/usr/bin/codesign", "--verify", "--strict", libexec/name
      assert_match "com.apple.security.hypervisor", shell_output("/usr/bin/codesign -d --entitlements - --xml #{libexec/name}")
    end
    assert_equal "stopped", shell_output("#{bin}/wick engine status").strip
    (testpath/"compose.yaml").write <<~YAML
      services:
        web:
          image: alpine
    YAML
    assert_equal "web", shell_output("#{bin}/wick compose -p smoke config --services").strip
    refute_predicate testpath/".wick", :exist?
  end
end
