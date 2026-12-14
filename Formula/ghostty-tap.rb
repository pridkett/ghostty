class GhosttyTap < Formula
  desc "Fork of the Ghostty terminal that plays Terminal Audio Protocol sound"
  homepage "https://github.com/pridkett/ghostty"
  license "MIT"
  head "https://github.com/pridkett/ghostty.git", branch: "tap-audio"

  depends_on "gettext" => :build
  depends_on xcode: ["26.0", :build]
  depends_on "zig" => :build
  depends_on :macos

  skip_clean "Ghostty TAP.app"

  def install
    ENV["ZIG_GLOBAL_CACHE_DIR"] = buildpath/"zig-global-cache"

    # Build the core library and resources, then the app. Calling xcodebuild
    # here rather than through zig lets us turn off the sandboxes of SwiftPM
    # and the Swift macro plugins, which can't start inside Homebrew's.
    args = %w[
      -Doptimize=ReleaseFast
      -Dxcframework-target=native
      -Demit-macos-app=false
      -Demit-xcframework=true
    ]
    system "zig", "build", *args

    xcodebuild "-project", "macos/Ghostty.xcodeproj",
               "-target", "Ghostty",
               "-configuration", "ReleaseLocal",
               "-arch", Hardware::CPU.arch.to_s,
               "-IDEPackageSupportDisableManifestSandbox=1",
               "-IDEPackageSupportDisablePluginExecutionSandbox=1",
               "OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox",
               "SYMROOT=#{buildpath}/macos/build",
               "COMPILER_INDEX_STORE_ENABLE=NO"

    prefix.install "macos/build/ReleaseLocal/Ghostty TAP.app"

    # Homebrew gives every library an install name under opt_prefix. Do that
    # to Sparkle now and sign again, inside out, or it would be done after the
    # install and break the app's signature.
    sparkle = "Contents/Frameworks/Sparkle.framework"
    app = prefix/"Ghostty TAP.app"
    dylib = "Versions/B/Sparkle"
    MachO::Tools.change_dylib_id(app/sparkle/dylib, "#{opt_prefix}/Ghostty TAP.app/#{sparkle}/#{dylib}")
    [app/sparkle, app].each do |path|
      system "/usr/bin/codesign", "--force", "--sign", "-",
             "--preserve-metadata=identifier,entitlements,flags", path
    end

    # Not named "ghostty", so that it can sit next to the official app.
    bin.write_exec_script prefix/"Ghostty TAP.app/Contents/MacOS/ghostty"
    mv bin/"ghostty", bin/"ghostty-tap"
  end

  def caveats
    <<~EOS
      To add Ghostty TAP to your Applications folder, remove any copy that is
      already there and then run:
        ln -s "#{opt_prefix}/Ghostty TAP.app" /Applications/
    EOS
  end

  test do
    assert_match "Ghostty", shell_output("#{bin}/ghostty-tap +version")
    assert_match "audio-protocol = true", shell_output("#{bin}/ghostty-tap +show-config --default")
  end
end
