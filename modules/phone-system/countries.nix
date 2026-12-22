{
  us = {
    language = "en";
    emergencyNumbers = [
      "911"
      "933"
    ];
    nationalDialing = ''
      exten => _NXXNXXXXXX,1,Goto(outbound-@company@,+1''${EXTEN},1)
      exten => _1NXXNXXXXXX,1,Goto(outbound-@company@,+''${EXTEN},1)
      exten => _011X.,1,Goto(outbound-@company@,+''${EXTEN:3},1)
    '';
    tones = ''
      [us]
      description=United States
      dial=350+440
      busy=480+620/500,0/500
      ring=440+480/2000,0/4000
      congestion=480+620/250,0/250
      callwaiting=440/300,0/10000
      info=!950/330,!1400/330,!1800/330,0
    '';
  };
  uk = {
    language = "en_GB";
    emergencyNumbers = [
      "999"
      "112"
    ];
    nationalDialing = ''
      exten => _0[1-9]XXXXXXXX.,1,Goto(outbound-@company@,+44''${EXTEN:1},1)
      exten => _00X.,1,Goto(outbound-@company@,+''${EXTEN:2},1)
    '';
    tones = ''
      [uk]
      description=United Kingdom
      dial=350+440
      busy=400/375,0/375
      ring=400+450/400,0/200,400+450/400,0/2000
      congestion=400/400,0/350,400/225,0/525
      callwaiting=400/100,0/4000
      info=!950/330,!1400/330,!1800/330,0
    '';
  };
}
