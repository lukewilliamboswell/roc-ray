## The RocRay modules that are pure: they call nothing in the host, so they
## work anywhere Roc does.
##
## Depend on this package to run an app's own pure modules without RocRay, for
## example from a test suite built on another platform. A module that
## imports `rr.Math` or `rr.Random` loads unchanged when the suite names this
## file as its `rr` package:
##
## ```roc
## app [target] { star: platform "...", rr: "../../platform/pure.roc" }
## ```
package [Camera, Color, Math, Physics, Random, Sprite, Url] {
	rand: "https://github.com/kili-ilo/roc-random/releases/download/0.9.3/HoULZB8QzktiNPYSe9myzy9JQzm1nMbjDPVWoA63QpVf.tar.zst",
}
