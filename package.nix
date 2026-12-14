{
  niceHaskell,
  saylandSrc,
}:
niceHaskell.mkPackageNoIFD {
  src = ./.;
  cabal2nix = ./cabal.nix;
  dependencies = {
    sayland = niceHaskell.mkPackageNoIFD {
      src = saylandSrc;
      cabal2nix = "${saylandSrc}/nix/cabal.nix";
    };
  };
}
