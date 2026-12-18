{ user, ... }:

{
  # Determinate already manages the Nix daemon, so nix-darwin shouldn't.
  nix.enable = false;

  nixpkgs.config.allowUnfree = true;
  nixpkgs.hostPlatform = "aarch64-darwin"; # use x86_64-darwin for Intel CPU

  system.primaryUser = user;
  users.users.${user} = {
    home = "/Users/${user}";
  };
  system.stateVersion = 6;
  system.defaults = {
    NSGlobalDomain = {
      AppleInterfaceStyle = "Dark";
      KeyRepeat = 2;          # fast key repeat
      InitialKeyRepeat = 15;  # short delay before repeat
      _HIHideMenuBar = false; # keep the menu bar visible
      AppleShowAllExtensions = true;
    };
    dock.autohide = false;
    finder.FXPreferredViewStyle = "Nlsv";  # list view by default
    finder.CreateDesktop = false;          # clean desktop
    trackpad.Clicking = true;              # tap to click
  };
  nix-homebrew = {
    enable = true;
    inherit user;
    autoMigrate = true;
  };
  homebrew = {
    enable = true;
    onActivation.cleanup = "zap";  # remove anything not listed here
    onActivation.autoUpdate = true;
    onActivation.extraFlags = [ "--force" ];
    taps = [ "incoai/tap" ];
    brews = [
      "gh"
      "herdr"
      "llama.cpp"  # llama-server, used by ~/Models/bin/start-qwen-flash-next.sh
      "incoai/tap/splash"
      "mas"  # Mac App Store CLI, used below to install Xcode
      # cordova-ios: CocoaPods for plugins, ios-deploy to run on a real iPhone
      "cocoapods"
      "ios-deploy"
    ];
    casks = [
      "wezterm"
      "claude-code"
      "codex"
      "antigravity"
      "antigravity-cli"
      "temurin@17"                # JDK 17 for cordova-android / Gradle
      "android-studio"            # emulator, logcat, debugging
      "android-commandlinetools"  # sdkmanager, used by home.nix to install the SDK
      "local"                     # WP Engine's Local, local WordPress development
    ];
  };

  # Xcode comes from the Mac App Store, not Homebrew. It is installed here rather
  # than through homebrew.masApps because mas 7 needs root to install apps, and
  # brew bundle runs as the user with no way to prompt for a password, so it
  # fails and aborts the whole activation. This step runs as root, after brew
  # bundle has installed mas, and only warns on failure (e.g. not signed in to
  # the App Store yet) so a fresh Mac still finishes bootstrapping.
  #
  # Once Xcode is there it becomes the active developer directory, and the iOS
  # simulator runtime (no longer bundled with Xcode) is downloaded. Both of those
  # need Apple's Xcode license accepted, which a person has to do, so until then
  # this only prints the command to run.
  system.activationScripts.postActivation.text = ''
    if [ ! -d /Applications/Xcode.app ]; then
      echo "installing Xcode from the Mac App Store (large download)..." >&2
      # `mas get`, not `mas install`: install only handles apps this Apple ID has
      # already gotten, while get also acquires free apps it never has.
      #
      # mas drops from root back to the logged-in user for the App Store parts,
      # and finds that user through SUDO_UID/SUDO_GID. Activation does not pass
      # those through from the `sudo darwin-rebuild` that started it, so without
      # them mas dies with "Failed to get sudo uid".
      if ! SUDO_USER=${user} \
           SUDO_UID="$(/usr/bin/id -u ${user})" \
           SUDO_GID="$(/usr/bin/id -g ${user})" \
           /opt/homebrew/bin/mas get 497799835; then
        echo "warning: Xcode install failed. Sign in to the App Store app, then run ./rebuild.sh again." >&2
      fi
    fi
    if [ -d /Applications/Xcode.app ]; then
      if [ "$(/usr/bin/xcode-select -p)" != /Applications/Xcode.app/Contents/Developer ]; then
        /usr/bin/xcode-select -s /Applications/Xcode.app
      fi
      if ! /usr/bin/xcodebuild -license check >/dev/null 2>&1; then
        echo "warning: accept the Xcode license once, then run ./rebuild.sh again:" >&2
        echo "  sudo xcodebuild -license" >&2
      else
        /usr/bin/xcodebuild -runFirstLaunch >/dev/null
        if ! /usr/bin/sudo -u ${user} /usr/bin/xcrun simctl list runtimes 2>/dev/null | grep -q '^iOS '; then
          echo "downloading the iOS simulator runtime..." >&2
          /usr/bin/sudo -u ${user} /usr/bin/xcodebuild -downloadPlatform iOS \
            || echo "warning: iOS simulator download failed; run ./rebuild.sh again to retry." >&2
        fi
      fi
    fi
  '';
}
