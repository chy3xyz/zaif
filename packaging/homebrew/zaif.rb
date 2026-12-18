# Homebrew formula template for zaif.
#
# This is a template, not a working tap: set `version` to the release tag
# without its leading v and replace the four sha256 values with the lines for
# zaif-v<version>-<target>.tar.gz from that release's SHA256SUMS file. Then
# copy it into a tap as Formula/zaif.rb and run `brew install zaif`.
class Zaif < Formula
  desc "Terminal-native personal agent with a persistent persona"
  homepage "https://github.com/chy3xyz/zaif"
  version "0.7.0"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/chy3xyz/zaif/releases/download/v#{version}/zaif-v#{version}-aarch64-macos.tar.gz"
      sha256 "REPLACE_WITH_SHA256_FOR_AARCH64_MACOS"
    end

    on_intel do
      url "https://github.com/chy3xyz/zaif/releases/download/v#{version}/zaif-v#{version}-x86_64-macos.tar.gz"
      sha256 "REPLACE_WITH_SHA256_FOR_X86_64_MACOS"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/chy3xyz/zaif/releases/download/v#{version}/zaif-v#{version}-aarch64-linux-musl.tar.gz"
      sha256 "REPLACE_WITH_SHA256_FOR_AARCH64_LINUX_MUSL"
    end

    on_intel do
      url "https://github.com/chy3xyz/zaif/releases/download/v#{version}/zaif-v#{version}-x86_64-linux-musl.tar.gz"
      sha256 "REPLACE_WITH_SHA256_FOR_X86_64_LINUX_MUSL"
    end
  end

  def install
    bin.install "zaif"
  end

  test do
    assert_match "zaif #{version}", shell_output("#{bin}/zaif --version")
  end
end
