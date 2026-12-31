{ lib }: {
  install = [
    ''cp ${./acknowledgments.yaml} "$macDir/acknowledgments.yaml"''
  ];
}
