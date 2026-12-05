{
  description = "dotfiles";

  inputs = {
    # Use `github:NixOS/nixpkgs/nixpkgs-26.05-darwin` to use Nixpkgs 26.05.
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    # Use `github:nix-darwin/nix-darwin/nix-darwin-26.05` to use Nixpkgs 26.05.
    nix-darwin.url = "github:nix-darwin/nix-darwin/nix-darwin-26.05";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";

    home-manager.url = "github:nix-community/home-manager/release-26.05";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    nix-homebrew.url = "github:zhaofengli/nix-homebrew";

    # Hermes Agent comes from its own flake, not Homebrew: its docs list
    # `brew install hermes-agent` as unsupported, and its install.sh appends to
    # ~/.zshrc, which home-manager links read-only. It keeps its own nixpkgs,
    # the one its release was built against.
    #
    # Pinned to v0.23.0, the last release that builds on aarch64-darwin. Every
    # later release fails its pnpm-deps hash check on macOS
    # (NousResearch/hermes-agent#150713); bump the tag once that is fixed.
    hermes-agent.url = "github:NousResearch/hermes-agent/v0.23.0";
  };

  outputs = inputs@{ self, nix-darwin, nix-homebrew, home-manager, nixpkgs, hermes-agent }:
    let
      # The one username line to change if this isn't your machine.
      # bootstrap.sh offers to rewrite this for you if your macOS username differs.
      user = "lwaterman";
    in
    {
      darwinConfigurations."mac" = nix-darwin.lib.darwinSystem {
        specialArgs = { inherit user; };
        modules = [
          ./configuration.nix
          nix-homebrew.darwinModules.nix-homebrew
          home-manager.darwinModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.backupFileExtension = "backup";
            home-manager.extraSpecialArgs = { inherit user; };
            home-manager.sharedModules = [ hermes-agent.homeManagerModules.default ];
            home-manager.users.${user} = import ./home.nix;
          }
        ];
      };
    };
}
