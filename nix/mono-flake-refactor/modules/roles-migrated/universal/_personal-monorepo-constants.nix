{ userBase, username }:
let
  personalMonorepoLocation = "${userBase}/${username}/PersonalMonorepo";

  atilsConfigDirectory = "${userBase}/${username}/.atils";
  atilsHelmDir = "${personalMonorepoLocation}/kubernetes/helm-charts";

  keepassDir = "${userBase}/${username}/KeePass";
in
{
  variables = {
    PERSONAL_MONOREPO_LOCATION = personalMonorepoLocation;

    ATILS_HELM_DIR = atilsHelmDir;
    ATILS_JOB_DIR = "${atilsHelmDir}/jobs";
    ATILS_CONFIG_DIRECTORY = atilsConfigDirectory;
    ATILS_CONTEXTS_DIRECTORY = "${atilsConfigDirectory}/contexts";

    KEEPASS_KEY_FILE_PATH = "${keepassDir}/MasterDatabase.key";
    KEEPASS_DB_PATH = "${keepassDir}/MasterDatabase.kdbx";
  };
}
