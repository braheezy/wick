
  depends_on arch: :arm64
  depends_on macos: :tahoe
  depends_on "dtc" => :build
  depends_on "libslirp"
  depends_on "python"

  allow_network_access! :build

  resource "buildctl" do
    url "https://github.com/moby/buildkit/releases/download/v0.26.2/buildkit-v0.26.2.darwin-arm64.tar.gz"
    sha256 "953ef5239e7404ee7d88430f8801e18127bb1fe38e29c3c2d45b1cf9b7460e69"
  end

  resource "zig" do
    url "https://ziglang.org/download/0.17.0/zig-aarch64-macos-0.17.0.tar.xz"
    sha256 "b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a"
  end

  resource "kernels" do
    url "@ASSETS@/wick-kernels-arm64.tar"
    sha256 "@KERNELS@"
  end

  def install
    pkgshare.install "LICENSE"
    resource("buildctl").stage do
      libexec.install Dir["**/buildctl"].fetch(0)
    end
    resource("zig").stage buildpath/"toolchain"
    resource("kernels").stage buildpath/"kernels"
    system buildpath/"toolchain/zig", "build", "wick-runtime", "--prefix", prefix,
           "-Doptimize=ReleaseSafe", "-Dmanaged=true", "-Dwick-version=#{version}",
           "-Dlibslirp-prefix=#{Formula["libslirp"].opt_prefix}", "-Dkernel-dir=#{buildpath}/kernels"
  end

  test do
    assert_match "v0.26.2", shell_output("#{libexec}/buildctl --version")
    %w[LICENSE NOTICE LICENSE.libxev LICENSE.libyaml Image builder.Image].each do |name|
      assert_predicate pkgshare/name, :file?
    end
    %w[wick-engine wick-builder].each do |name|
      system "/usr/bin/codesign", "--verify", "--strict", libexec/name
      assert_match "com.apple.security.hypervisor", shell_output("/usr/bin/codesign -d --entitlements - --xml #{libexec/name}")
      assert_match "#{Formula["libslirp"].opt_lib}/libslirp.", shell_output("/usr/bin/otool -L #{libexec/name}")
    end
    refute_match "libslirp.", shell_output("/usr/bin/otool -L #{bin}/wick")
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
