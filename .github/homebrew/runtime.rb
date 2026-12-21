
  depends_on arch: :arm64
  depends_on macos: :tahoe
  depends_on "dtc" => :build
  depends_on "libslirp"

  allow_network_access! :build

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
    resource("zig").stage buildpath/"toolchain"
    resource("kernels").stage buildpath/"kernels"
    system buildpath/"toolchain/zig", "build", "wick-runtime", "--prefix", prefix,
           "-Doptimize=ReleaseSafe", "-Dmanaged=true", "-Dwick-version=#{version}",
           "-Dlibslirp-prefix=#{Formula["libslirp"].opt_prefix}", "-Dkernel-dir=#{buildpath}/kernels"
  end

  test do
    assert_equal %w[wick-builder wick-engine], libexec.children.map { |path| path.basename.to_s }.sort
    %w[LICENSE NOTICE LICENSE.libxev LICENSE.zig-yaml Image builder.Image].each do |name|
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
