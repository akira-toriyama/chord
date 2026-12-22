# The source of this formula is packaging/homebrew/chord.rb in
# akira-toriyama/chord. Edit that file, not Formula/chord.rb in
# akira-toriyama/homebrew-tap. At every published release of chord, the
# update-tap workflow copies the file from the release tag over the tap's
# formula and fills in `url` and `sha256`, which hold placeholders in the
# source. The workflow refuses to overwrite an edit made in the tap unless the
# file at the release tag holds the same edit.
class Chord < Formula
  desc "Global keyboard + mouse hotkey daemon for macOS"
  homepage "https://github.com/akira-toriyama/chord"
  url "https://github.com/akira-toriyama/chord/archive/refs/tags/v0.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"
  head "https://github.com/akira-toriyama/chord.git", branch: "main"

  # Builds with the Swift toolchain from Xcode *or* the Command Line Tools;
  # a full Xcode.app is not required. swift-tools-version 6.0 needs a Swift 6
  # toolchain — older toolchains fail fast with a clear version error.
  # macOS 26 (Tahoe) is the floor: chord's Package.swift declares
  # `platforms: [.macOS("26.0")]`.
  depends_on macos: :tahoe

  def install
    # A plist that holds only the version, for the linker to put into the
    # binary. Started through the bin/chord symlink, chord does not find
    # Chord.app, and Bundle.main reads this plist.
    system "/usr/libexec/PlistBuddy", "-c",
           "Add :CFBundleShortVersionString string #{version}", buildpath/"version.plist"

    # SwiftPM resolves sill + swift-toml-edit (and their transitive
    # packages) from GitHub; --disable-sandbox lets swiftpm fetch and
    # write its cache under brew's restricted home.
    system "swift", "build", "--disable-sandbox", "-c", "release",
           "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
           "-Xlinker", "__info_plist", "-Xlinker", buildpath/"version.plist"

    app = prefix/"Chord.app"
    (app/"Contents/MacOS").mkpath
    (app/"Contents/Resources").mkpath
    cp "Info.plist", app/"Contents/Info.plist"
    cp ".build/release/chord", app/"Contents/MacOS/chord"

    # Info.plist's CFBundleIconFile = AppIcon. A tarball that holds no
    # assets/icon/chord.icns installs Chord.app without an icon.
    icns = "assets/icon/chord.icns"
    cp icns, app/"Contents/Resources/AppIcon.icns" if File.exist?(icns)

    # Stamp the release version. The one in the committed Info.plist is
    # written by hand.
    system "/usr/libexec/PlistBuddy", "-c",
           "Set :CFBundleShortVersionString #{version}", app/"Contents/Info.plist"

    # Ship the signing script, the default config and the LaunchAgent
    # template under share/, so that users need no clone of the source
    # repo for the persistent identity (the caveats) or auto-start.
    pkgshare.install "setup-signing-cert.sh", "app.vars" # the script reads app.vars beside it
    pkgshare.install "config.toml"
    pkgshare.install(
      "packaging/launchd/com.chord.chord.plist.in" => "launchagent.plist.in",
    )
    chmod 0755, pkgshare/"setup-signing-cert.sh"

    # Ad-hoc sign the bundle. We intentionally don't try to set up
    # the persistent `chord-dev` identity here — Homebrew's build
    # sandbox blocks `security` from touching the user's login
    # keychain, so any attempt would fail silently and fall back to
    # ad-hoc anyway. The user runs `chord daemon --resign` once after
    # install / upgrade to swap in the stable identity (when the
    # binary doubles as a CLI tool with full keychain access via the
    # user's interactive shell, not brew's sandbox).
    system "codesign", "--force", "--sign", "-", app

    # Same binary doubles as the thin CLI client (`chord daemon
    # --reload`, `chord config --validate`, …).
    bin.install_symlink app/"Contents/MacOS/chord" => "chord"
  end

  service do
    run [opt_bin/"chord"]
    # Restart only on SUCCESSFUL exit, NOT on every crash. chord
    # exits 1 when Accessibility is not yet granted (so the user
    # sees `Permissions.promptForAccessibility()` once), and a plain
    # `keep_alive true` turns that into an infinite respawn loop —
    # macOS shows the AX prompt over and over until the user grants
    # it. The `successful_exit` form (equivalent to
    # `KeepAlive = { SuccessfulExit = true }` in launchd) breaks
    # that loop while still restarting after a deliberate
    # `chord --quit` or natural shutdown.
    keep_alive successful_exit: true
    log_path var/"log/chord.log"
    error_log_path var/"log/chord.log"
    # Homebrew's default PATH is bare — Add Homebrew + system PATH so any
    # `action-shell = "..."` calling brew-installed tools (yabai, fzf, …)
    # actually finds them. Mirrors the LaunchAgent template chord ships.
    environment_variables PATH: "/opt/homebrew/bin:/opt/homebrew/sbin:" \
                                "/usr/local/bin:/usr/bin:/bin:" \
                                "/usr/sbin:/sbin"
  end

  def caveats
    <<~EOS
      chord is a global keyboard + mouse hotkey daemon (LSUIElement, no
      Dock icon). It taps every key + button event the OS produces, so it
      needs the Accessibility grant once.

      ── One-time signing setup (preserves Accessibility across upgrades) ──

      Homebrew's build sandbox can't touch your login keychain, so
      `brew install`/`brew upgrade chord` produces an ad-hoc-signed
      Chord.app — macOS would otherwise re-prompt for Accessibility
      every upgrade. Run these ONCE on first install:

        #{opt_pkgshare}/setup-signing-cert.sh   # creates 'chord-dev' identity
        chord daemon --resign                     # re-signs Chord.app + restart

      After every subsequent `brew upgrade chord`, just run:

        chord daemon --resign

      Verify the persistent identity took:

        codesign -dvv #{opt_prefix}/Chord.app
        # expect: Authority=chord-dev

      ── First-run setup ──

        1) Drop the config template (every binding in it is commented
           out — uncomment the ones you want):
             mkdir -p ~/.config/chord
             cp #{opt_pkgshare}/config.toml ~/.config/chord/config.toml
             $EDITOR ~/.config/chord/config.toml
        2) Launch the daemon once so macOS shows the AX prompt:
             open #{opt_prefix}/Chord.app
        3) Grant Accessibility to "chord" (System Settings → Privacy &
           Security → Accessibility), then relaunch with `chord`.
        4) (Optional) auto-start on login via Homebrew services:
             brew services start chord

      CLI (no daemon needed for these):
        chord config --validate            parse config.toml
        chord config --validate --strict   CI mode — warnings + drops exit 1
        chord config --doctor              report AX / config / daemon liveness
        chord --help                       all domains and verbs

      Client commands (talk to the running daemon over DNC):
        chord daemon --reload              re-read config.toml live
        chord daemon --pause               suspend all bindings
        chord daemon --resume              re-enable bindings
        chord daemon --toggle              flip paused ↔ resumed (handy hotkey)
        chord daemon --show                show last status line
        chord daemon --quit                terminate the running daemon
    EOS
  end

  test do
    assert_path_exists prefix/"Chord.app/Contents/MacOS/chord"
    # --version and `config --validate` touch no event tap / AX — safe
    # in the brew test sandbox. chord reads
    # $XDG_CONFIG_HOME/chord/config.toml; the shipped template stands
    # in for the user's file.
    assert_match version.to_s, shell_output("#{bin}/chord --version")
    # chord --version prints a constant from chord's source, so the two
    # versions that install writes have checks of their own: the plist in the
    # binary, and Chord.app's Info.plist.
    assert_match "\"CFBundleShortVersionString\" = \"#{version}\";",
                 shell_output("launchctl plist __TEXT,__info_plist #{bin}/chord")
    assert_equal version.to_s,
                 shell_output("plutil -extract CFBundleShortVersionString raw " \
                              "#{prefix}/Chord.app/Contents/Info.plist").chomp
    (testpath/"chord").mkpath
    cp pkgshare/"config.toml", testpath/"chord/config.toml"
    ENV["XDG_CONFIG_HOME"] = testpath.to_s
    system bin/"chord", "config", "--validate"
  end
end
