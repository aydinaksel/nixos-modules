directory:

directory // rec {
  addressParts = address:
    let
      parts = builtins.split "@" address;
    in
    {
      localPart = builtins.elemAt parts 0;
      domain = builtins.elemAt parts 2;
    };

  localPartOf = address: (addressParts address).localPart;

  domainOf = address: (addressParts address).domain;

  addressesOf = address: mailbox:
    [ address ] ++ map (domain: "${localPartOf address}@${domain}") mailbox.aliasDomains;

  sharedMailboxesFor = member:
    builtins.filter (shared: builtins.elem member directory.sharedMailboxes.${shared}.members)
      (builtins.attrNames directory.sharedMailboxes);

  sharedMailboxAddresses = address: addressesOf address directory.sharedMailboxes.${address};

  sendingAddressesFor = member:
    builtins.concatMap sharedMailboxAddresses (sharedMailboxesFor member);
}
