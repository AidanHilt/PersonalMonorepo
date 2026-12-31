# Cases for the flake's exported assembler, `lib.assembleScript` (see
# ../README.md, "Assembling script text from another flake"). flake.nix turns
# each case into a `checks.<system>.assemble-script-<case>` derivation and
# feeds them all into the `agent-validate` aggregate; a failed case fails the
# build at evaluation time, printing the expected and actual text.
#
# Every case is evaluated through `assembleScript`, which flake.nix binds to
# the flake output `self.lib.assembleScript` rather than to the internal let
# binding -- that is what makes these cases also the test that the interface
# is usable from outside this flake.
#
# A case is either
#
#   { actual = <call>; expect = "<exact assembled text>"; }
#
# or, for a call that must fail,
#
#   { actual = <call>; expectThrow = true; }
#
# Nothing here runs a sub-process or touches the network: the fixtures are
# plain lib.sh files read at evaluation time.
{
  lib,
  assembleScript,
  scriptsDir,
  fixtures,
}:
let
  concat = lib.concatStrings;

  # A built-in lib's text as `assembleScript` emits it. Only libs whose
  # directory holds nothing but a lib.sh are used below, because the `./`
  # rewrite would otherwise change the text relative to the raw file (see
  # ../IMPLEMENTERS.md, "How it works").
  builtinLibText = name: builtins.readFile (scriptsDir + "/libs/${name}/lib.sh");

  # A custom library directory's `<dir>/<name>/lib.sh`.
  fixtureLibText = dir: name: builtins.readFile (fixtures + "/${dir}/${name}/lib.sh");

  # The documented `./` rewrite rule (scripts/IMPLEMENTERS.md, "How it
  # works"), for the one case that expects a rewritten custom lib.
  rewriteLocalPaths =
    dir: text:
    builtins.replaceStrings
      [
        "\n./"
        " ./"
        "\t./"
        "\"./"
        "'./"
        "(./"
        "=./"
      ]
      [
        "\n${dir}/"
        " ${dir}/"
        "\t${dir}/"
        "\"${dir}/"
        "'${dir}/"
        "(${dir}/"
        "=${dir}/"
      ]
      text;

  builtinScriptText = "#include args-and-help\n#include printing-and-output\n#include env-checks\necho main\n";

  customScriptText = "#include custom-alpha\n#include custom-gamma\n#include env-checks\necho custom\n";
in
{
  # A consumer's plain call: a name and some text, nothing else. Text with no
  # `#include` comes back byte-for-byte unchanged.
  external-default = {
    actual = assembleScript {
      name = "external-demo";
      text = "#!/bin/bash\nset -euo pipefail\necho demo\n";
    };
    expect = "#!/bin/bash\nset -euo pipefail\necho demo\n";
  };

  # Built-in libs keep assembling exactly as the flake's own scripts always
  # have: dependency-first order, and one emission per lib. args-and-help and
  # env-checks both include printing-and-output, and the script includes it
  # too, so all three collapse into a single leading copy.
  builtin-transitive-order-and-dedup = {
    actual = assembleScript {
      name = "builtin-demo";
      text = builtinScriptText;
    };
    expect = concat [
      (builtinLibText "printing-and-output")
      "\n"
      (builtinLibText "args-and-help")
      "\n"
      (builtinLibText "env-checks")
      "\n"
      builtinScriptText
    ];
  };

  # An explicit null custom directory is the same call as omitting it.
  null-custom-dir-matches-omitted = {
    actual = assembleScript {
      name = "builtin-demo";
      text = builtinScriptText;
      customLibraryDir = null;
    };
    expect = concat [
      (builtinLibText "printing-and-output")
      "\n"
      (builtinLibText "args-and-help")
      "\n"
      (builtinLibText "env-checks")
      "\n"
      builtinScriptText
    ];
  };

  # Custom libs join the built-in set: the script includes a custom lib, that
  # custom lib includes another custom lib, and both of them include built-in
  # libs (`printing-and-output` transitively through `custom-gamma` and
  # directly through `custom-alpha`). Ordering is dependency-first end to end
  # -- printing-and-output, custom-gamma, custom-beta, custom-alpha,
  # env-checks -- and printing-and-output is emitted once despite being
  # reached four ways.
  custom-and-builtin-cross-includes = {
    actual = assembleScript {
      name = "custom-demo";
      text = customScriptText;
      customLibraryDir = fixtures + "/libs";
    };
    expect = concat [
      (builtinLibText "printing-and-output")
      "\n"
      (fixtureLibText "libs" "custom-gamma")
      "\n"
      (fixtureLibText "libs" "custom-beta")
      "\n"
      (fixtureLibText "libs" "custom-alpha")
      "\n"
      (builtinLibText "env-checks")
      "\n"
      customScriptText
    ];
  };

  # The custom directory is per call: a custom lib is not visible without it.
  custom-lib-invisible-without-dir = {
    actual = assembleScript {
      name = "custom-absent";
      text = "#include custom-alpha\necho hi\n";
    };
    expectThrow = true;
  };

  # A custom lib may not take a built-in lib's name, and the collision is
  # rejected even when the text includes nothing at all.
  custom-lib-collides-with-builtin = {
    actual = assembleScript {
      name = "collision";
      text = "#include printing-and-output\necho hi\n";
      customLibraryDir = fixtures + "/colliding-libs";
    };
    expectThrow = true;
  };

  custom-lib-collides-without-any-include = {
    actual = assembleScript {
      name = "collision-unused";
      text = "echo hi\n";
      customLibraryDir = fixtures + "/colliding-libs";
    };
    expectThrow = true;
  };

  # A custom directory entry that is a directory without a lib.sh is a hard
  # error, not a silently ignored lib.
  custom-lib-entry-without-lib-sh = {
    actual = assembleScript {
      name = "malformed";
      text = "echo hi\n";
      customLibraryDir = fixtures + "/no-lib-sh";
    };
    expectThrow = true;
  };

  # Non-directory entries are ignored, so a library directory with no libs
  # behaves exactly like no custom directory.
  custom-dir-with-only-files = {
    actual = assembleScript {
      name = "files-only";
      text = builtinScriptText;
      customLibraryDir = fixtures + "/files-only";
    };
    expect = concat [
      (builtinLibText "printing-and-output")
      "\n"
      (builtinLibText "args-and-help")
      "\n"
      (builtinLibText "env-checks")
      "\n"
      builtinScriptText
    ];
  };

  # Diagnostics: a missing lib (built-in set only and with a custom directory
  # given), an include cycle spanning two custom libs, and a function defined
  # both by a custom lib and by the script.
  missing-lib = {
    actual = assembleScript {
      name = "missing";
      text = "#include no-such-lib\necho hi\n";
    };
    expectThrow = true;
  };

  missing-lib-with-custom-dir = {
    actual = assembleScript {
      name = "missing";
      text = "#include no-such-lib\necho hi\n";
      customLibraryDir = fixtures + "/libs";
    };
    expectThrow = true;
  };

  include-cycle-across-custom-libs = {
    actual = assembleScript {
      name = "cycle";
      text = "#include cycle-a\necho hi\n";
      customLibraryDir = fixtures + "/cycle-libs";
    };
    expectThrow = true;
  };

  duplicate-function-between-script-and-custom-lib = {
    actual = assembleScript {
      name = "duplicate";
      text = "custom_beta() {\n  printf 'shadowed\\n'\n}\n#include custom-beta\n";
      customLibraryDir = fixtures + "/libs";
    };
    expectThrow = true;
  };

  # `./` handling follows the directory a lib was read from: a custom lib
  # directory with extra files gets its path tokens rewritten to that
  # directory, while one holding only a lib.sh is left untouched.
  custom-lib-local-path-rewrite = {
    actual = assembleScript {
      name = "rewrite";
      text = "#include custom-path\n#include custom-plain\necho hi\n";
      customLibraryDir = fixtures + "/rewrite-libs";
    };
    expect = concat [
      (rewriteLocalPaths (toString (fixtures + "/rewrite-libs/custom-path")) (
        fixtureLibText "rewrite-libs" "custom-path"
      ))
      "\n"
      (fixtureLibText "rewrite-libs" "custom-plain")
      "\n"
      "#include custom-path\n#include custom-plain\necho hi\n"
    ];
  };
}
