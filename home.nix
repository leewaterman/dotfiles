{ config, lib, pkgs, user, ... }:

let
  dotfiles = "${config.home.homeDirectory}/.dotfiles";
  javaHome = "/Library/Java/JavaVirtualMachines/temurin-17.jdk/Contents/Home";
  androidHome = "${config.home.homeDirectory}/Library/Android/sdk";
  npmGlobal = "${config.home.homeDirectory}/.npm-global";
  # Cordova CLI comes from npm, not nixpkgs: the nixpkgs build copies its project
  # template out of the read-only Nix store, so `cordova create` makes read-only
  # projects and then fails writing config.xml.
  cordovaVersion = "13.0.0";
  # Android SDK pieces cordova-android 15 builds against (SDK 36, build-tools 36),
  # plus an emulator image to test on.
  androidSdkPackages = [
    "cmdline-tools;latest"
    "platform-tools"
    "emulator"
    "platforms;android-36"
    "build-tools;36.0.0"
    "system-images;android-36;google_apis;arm64-v8a"
  ];
in

{
  home.username = user;
  home.homeDirectory = "/Users/${user}";
  home.stateVersion = "24.11";
  home.packages = with pkgs; [
    # cli i use constantly
    ripgrep   # fast search
    fd        # fast find
    fzf       # fuzzy finder
    jq        # json on the command line
    lazygit
    neovim
    # the font everything renders in
    nerd-fonts.hack
    # cordova app development (Xcode, CocoaPods, ios-deploy, Android Studio and
    # JDK 17 come from configuration.nix)
    nodejs
    gradle    # cordova-android uses it to generate each project's gradle wrapper
  ];
  # Hermes Agent (hermes, hermes-acp) from the flake input in flake.nix. Only
  # the command line: no gateway service. Its state stays in ~/.hermes.
  # Its flake builds nothing for Intel Macs, so an x86_64-darwin build leaves
  # it out instead of failing.
  programs.hermes-agent.enable = pkgs.stdenv.hostPlatform.isAarch64;
  fonts.fontconfig.enable = true;
  home.sessionVariables = {
    EDITOR = "nvim";
    # cordova-android needs JDK 17 (temurin@17 cask) and the Android SDK location
    JAVA_HOME = javaHome;
    ANDROID_HOME = androidHome;
    ANDROID_SDK_ROOT = androidHome;
    # global npm installs go in your home folder, not the read-only Nix store
    NPM_CONFIG_PREFIX = npmGlobal;
    LANG = "en_US.UTF-8";  # CocoaPods refuses to run without a UTF-8 locale
  };
  home.sessionPath = [
    # tools that install themselves here (treehouse, no-mistakes)
    "${config.home.homeDirectory}/.local/bin"
    "${npmGlobal}/bin"
    "${androidHome}/platform-tools"
    "${androidHome}/emulator"
  ];

  # Activation runs with a minimal PATH, so both steps below put node and the
  # standard macOS tools (awk etc., used by avdmanager) on it themselves. Each
  # runs in a ( subshell ) so that PATH change can't leak into home-manager's
  # own later steps, which need GNU coreutils (readlink -e) ahead of /usr/bin.
  home.activation.cordovaCli = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    (
    export PATH="${pkgs.nodejs}/bin:/usr/bin:/bin:$PATH"
    if [ "$("${npmGlobal}/bin/cordova" --version 2>/dev/null)" != "${cordovaVersion}" ]; then
      run env NPM_CONFIG_PREFIX="${npmGlobal}" \
        npm install --global --no-fund --no-audit --no-update-notifier "cordova@${cordovaVersion}"
    fi
    )
  '';

  # Install the Android SDK packages above and create a test emulator. Google's
  # SDK licenses must be accepted by a person first, so until they are this only
  # prints what to run. sdkmanager comes from the android-commandlinetools cask.
  home.activation.androidSdk = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    (
    export JAVA_HOME="${javaHome}"
    export PATH="/usr/bin:/bin:$PATH"
    sdkmanager=/opt/homebrew/bin/sdkmanager
    if [ ! -x "$sdkmanager" ] || [ ! -d "$JAVA_HOME" ]; then
      echo "android sdk: sdkmanager or JDK 17 missing, skipping" >&2
    elif [ ! -f "${androidHome}/licenses/android-sdk-license" ]; then
      echo "android sdk: accept Google's SDK licenses once, then run ./rebuild.sh again:" >&2
      echo "  sdkmanager --sdk_root=${androidHome} --licenses" >&2
    else
      missing=0
      for pkg in ${lib.escapeShellArgs androidSdkPackages}; do
        [ -d "${androidHome}/$(echo "$pkg" | tr ';' '/')" ] || missing=1
      done
      if [ "$missing" = 1 ]; then
        run "$sdkmanager" --sdk_root="${androidHome}" --install ${lib.escapeShellArgs androidSdkPackages}
      fi
      avdmanager="${androidHome}/cmdline-tools/latest/bin/avdmanager"
      if [ -x "$avdmanager" ] && ! "$avdmanager" list avd -c 2>/dev/null | grep -qx cordova_test; then
        run "$avdmanager" create avd --name cordova_test --device pixel_8 \
          --package "system-images;android-36;google_apis;arm64-v8a" </dev/null
      fi
    fi
    )
  '';

  programs.zsh = {
    enable = true;
    autosuggestion.enable = true;      # ghost text from history
    syntaxHighlighting.enable = true;  # commands turn green when valid
    initContent = ''
      bindkey '^f' autosuggest-accept
      # The android-commandlinetools cask also links sdkmanager/avdmanager into
      # /opt/homebrew/bin, but those point at the cask's own empty SDK. Put the
      # real SDK's copies first so cordova and you see the installed packages.
      typeset -U path
      path=("${androidHome}/cmdline-tools/latest/bin" $path)
    '';
    shellAliases = {
      ".." = "cd ..";
      add = "git add .";
      push = "git push";
      pull = "git pull";
      m = "git switch main";
      vi = "nvim";
      cc = "claude --dangerously-skip-permissions";
      co = "codex --full-auto";
    };
  };

  programs.starship = {
    enable = true;
    settings = {
      add_newline = false;
      format = "$directory$git_branch$git_status$cmd_duration$line_break$character";
      character = {
        success_symbol = "[❯](purple)";
        error_symbol = "[❯](red)";
      };
      cmd_duration.format = "[$duration]($style) ";
    };
  };

  # Edit-in-place: the real file stays in my repo, ~/.config just points at it.
  home.file.".config/wezterm".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.config/wezterm";
  home.file.".config/nvim".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.config/nvim";
  home.file.".config/herdr".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.config/herdr";
  home.file.".claude/settings.json".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.claude/settings.json";

  # Keep Pi's credential and runtime state local by linking only authored files and directories.
  home.file.".pi/agent/themes".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.pi/agent/themes";
  home.file.".pi/agent/extensions".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.pi/agent/extensions";
  home.file.".pi/agent/models.json".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.pi/agent/models.json";
  home.file.".pi/agent/settings.json".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/.pi/agent/settings.json";

  home.file.".claude/CLAUDE.md".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/AGENTS.md";
  home.file.".codex/AGENTS.md".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/AGENTS.md";
  home.file.".config/opencode/AGENTS.md".source =
    config.lib.file.mkOutOfStoreSymlink "${dotfiles}/home/AGENTS.md";
}
