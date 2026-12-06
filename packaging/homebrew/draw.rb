class Draw < Formula
  desc "DCF-native OCI container & golden VM image baker with SPDX/CycloneDX SBOMs and DSSE SLSA v1.0 provenance"
  homepage "https://github.com/17robots/draw"
  version "0.9.1"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/17robots/draw/releases/download/v#{version}/draw-#{version}-macos-aarch64.tar.gz"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/17robots/draw/releases/download/v#{version}/draw-#{version}-linux-x86_64.tar.gz"
    end
  end

  def install
    bin.install "bin/draw"
  end

  test do
    assert_match "draw #{version}", shell_output("#{bin}/draw version")
  end
end
