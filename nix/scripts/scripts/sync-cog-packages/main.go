// Command sync-cog-packages discovers releasable packages under this
// repository's two package roots and keeps cog.toml in sync with them.
//
// Root 1, the container images directory (default nix/custom-images/images):
//
// self-versioned packages (values.nix has a literal `tag` field) have
// their [monorepo.packages.*] entries synced into the generated section of
// cog.toml, leaving the hand-maintained fixed section untouched.
//
// package-versioned packages (values.nix has a literal `versionPackage`
// field instead) are never written to cog.toml — they're excluded
// from cocogitto entirely, since their version tracks a nixpkgs
// attribute rather than conventional-commit history.
//
// Root 2, the Kubernetes operators directory (default
// kubernetes/operators/operators): every directory holding a go.mod is an
// operator, and every operator is self-versioned. Its version lives in the
// operator's VERSION file, which the generated per-package bump hook
// rewrites; that same file is what the operators flake reads as its
// chart/app/image version. Both roots share one namespace of package names,
// and a collision across them is a hard error.
//
// -list=selfVersioned / -list=packageVersioned print the discovered packages of
// that category as JSON, for consumption by a GH Actions build matrix.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"

	"sync-cog-packages/internal/cogtoml"
	"sync-cog-packages/internal/discover"
)

func main() {
	root := flag.String("root", ".", "repo root")
	imagesDir := flag.String("images-dir", "nix/custom-images/images", "container images root, relative to root")
	operatorsDir := flag.String("operators-dir", "kubernetes/operators/operators", "operators root, relative to root")
	cogTomlPath := flag.String("cog-toml", "cog.toml", "path to cog.toml, relative to root")
	check := flag.Bool("check", false, "report whether cog.toml changes are needed without writing; exit 1 if so (self-versioned only)")
	list := flag.String("list", "", `print discovered packages as JSON instead of syncing cog.toml; one of "selfVersioned" or "packageVersioned"`)
	flag.Parse()

	if err := run(*root, *imagesDir, *operatorsDir, *cogTomlPath, *check, *list); err != nil {
		fmt.Fprintln(os.Stderr, "sync-cog-packages: error:", err)
		os.Exit(2)
	}
}

func run(root, imagesDir, operatorsDir, cogTomlRel string, check bool, list string) error {
	pkgs, err := discover.DiscoverAll(root, imagesDir, operatorsDir)
	if err != nil {
		return err
	}

	if list != "" {
		return printList(pkgs, list)
	}

	// cog.toml only ever reflects self-versioned packages —
	// package-versioned packages are intentionally invisible to cocogitto.
	selfVersioned := discover.FilterCategory(pkgs, discover.SelfVersioned)
	return syncCogToml(root, cogTomlRel, selfVersioned, check)
}

// listEntry is the JSON shape emitted by -list. Fields irrelevant to
// a given category are simply omitted (empty string) rather than
// having two separate types, to keep consumption on the Actions side
// (fromJson(...)) straightforward regardless of category. `source` is
// always set: CI uses it to scope a change in one flake's scaffolding to
// that root's packages only.
//
// tagPrefix is the package's full cocogitto 7 tag prefix — package name +
// monorepo version separator + the global tag_prefix from cog.toml, e.g.
// "miura-v" — so tagPrefix+tag is the real git tag ("miura-v0.1.0"). It is
// computed from the package name, not read out of cog.toml: the 7.x schema
// has no per-package tag_prefix field at all.
type listEntry struct {
	Name            string `json:"name"`
	Dir             string `json:"dir"`
	Source          string `json:"source"`
	ValuesNixPath   string `json:"valuesNixPath,omitempty"`
	VersionFilePath string `json:"versionFilePath,omitempty"`
	TagPrefix       string `json:"tagPrefix"`
	Tag             string `json:"tag,omitempty"`
	VersionPackage  string `json:"versionPackage,omitempty"`
}

func printList(pkgs []discover.Package, list string) error {
	var cat discover.Category
	switch list {
	case "selfVersioned":
		cat = discover.SelfVersioned
	case "packageVersioned":
		cat = discover.PackageVersioned
	default:
		return fmt.Errorf(`invalid -list value %q, must be "selfVersioned" or "packageVersioned"`, list)
	}

	filtered := discover.FilterCategory(pkgs, cat)
	entries := make([]listEntry, 0, len(filtered))
	for _, p := range filtered {
		entries = append(entries, listEntry{
			Name:            p.Name,
			Dir:             p.Dir,
			Source:          p.Source.String(),
			ValuesNixPath:   p.ValuesNixPath,
			VersionFilePath: p.VersionFilePath,
			TagPrefix:       p.TagPrefix(),
			Tag:             p.Tag,
			VersionPackage:  p.VersionPackage,
		})
	}

	enc := json.NewEncoder(os.Stdout)
	return enc.Encode(entries)
}

func syncCogToml(root, cogTomlRel string, selfVersioned []discover.Package, check bool) error {
	cogTomlAbs := root + string(os.PathSeparator) + cogTomlRel
	rawBytes, err := os.ReadFile(cogTomlAbs)
	if err != nil {
		return fmt.Errorf("reading %s: %w", cogTomlRel, err)
	}

	fixedPrefix, generatedSuffix, err := cogtoml.Split(string(rawBytes))
	if err != nil {
		return err
	}

	extras, err := cogtoml.ParseExistingExtras(generatedSuffix)
	if err != nil {
		return err
	}

	newPkgs := cogtoml.Build(selfVersioned, extras)
	newSuffix := cogtoml.Render(newPkgs)

	if check {
		oldPkgs, err := cogtoml.ParseExistingPackagesForDiff(generatedSuffix)
		if err != nil {
			return err
		}
		diff := cogtoml.ComputeDiff(oldPkgs, newPkgs)
		if diff.Empty() {
			fmt.Println("sync-cog-packages: cog.toml is up to date")
			return nil
		}
		if len(diff.Added) > 0 {
			fmt.Println("would add:   ", diff.Added)
		}
		if len(diff.Removed) > 0 {
			fmt.Println("would remove:", diff.Removed)
		}
		if len(diff.Changed) > 0 {
			fmt.Println("would change:", diff.Changed)
		}
		os.Exit(1)
	}

	if generatedSuffix == newSuffix {
		fmt.Println("sync-cog-packages: cog.toml already up to date, no changes")
		return nil
	}

	if err := cogtoml.WriteFile(cogTomlAbs, fixedPrefix, newSuffix); err != nil {
		return fmt.Errorf("writing %s: %w", cogTomlRel, err)
	}

	fmt.Printf("sync-cog-packages: wrote %d self-versioned package(s) to %s\n", len(newPkgs), cogTomlRel)
	for _, p := range newPkgs {
		fmt.Printf("  - %s\n", p.Name)
	}
	return nil
}
