locals {
  # Adding a protected app is one entry here, plus the components/oidc component
  # in the app's own kustomization.yaml.
  #
  #   display_name  the tile's label on authentik's user dashboard
  #   hostnames     must match the HTTPRoute's hostnames exactly
  #   groups        allowed in; EMPTY MEANS EVERY AUTHENTICATED USER
  #   sub_mode      claim authentik puts in `sub`; only set when the app makes a
  #                 user record out of it
  #   include_claims_in_id_token
  #                 only for an app that reads the id token itself
  #   app_group     the dashboard heading; unset puts it under name_prefix
  apps = {
    # ── apps that speak OIDC themselves ───────────────────────────────────────
    # No components/oidc here: a gateway-level SecurityPolicy 302s the Immich
    # mobile app's /api/* calls to a login page it cannot render, so Immich runs
    # its own OAuth and the route stays open at the gateway.
    immich = {
      display_name = "Immich"
      description  = "Photo and video library."
      hostnames    = ["immich.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/immich.svg"
      # Its own group, which also carries immich_quota. See groups.tf.
      groups = ["immich"]
      # Immich makes a user record per login, so `sub` has to be readable.
      sub_mode                   = "user_username"
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://immich.${var.domain}/auth/login",
        "https://immich.${var.domain}/user-settings",
        # The mobile app's custom scheme; it has no host to match on.
        "app.immich:///oauth-callback",
      ]
    }

    trek = {
      display_name = "TREK"
      description  = "Travel planner."
      hostnames    = ["trek.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/trek.svg"
      # Its own groups, so travel companions get in without being handed the
      # cluster's admin UIs. trek-admin is also what OIDC_ADMIN_VALUE matches.
      groups = ["trek", "trek-admin"]
      # TREK makes a user record per login and reads the id token itself.
      sub_mode                   = "user_username"
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://trek.${var.domain}/api/auth/oidc/callback",
      ]
    }

    dvinyl = {
      display_name = "DVinyl"
      description  = "Record collection."
      hostnames    = ["vinyl.${var.domain}"]
      icon         = "https://raw.githubusercontent.com/Kyonew/DVinyl/main/public/ressources/logo.png"
      # DVinyl gates login on dvinyl-user itself; admins need both groups.
      groups = ["dvinyl-user", "dvinyl-admin"]
      # DVinyl links SSO to an existing account only when email_verified is true.
      email_verified = true
      # DVinyl provisions a user per login and reads the id token itself.
      sub_mode                   = "user_username"
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://vinyl.${var.domain}/login/oidc/callback",
      ]
    }

    gokapi = {
      display_name = "Gokapi"
      description  = "File sharing."
      hostnames    = ["share.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/png/gokapi.png"
      groups       = ["gokapi"]
      # Gokapi keys users on the userinfo email, so sub and the id token are unused.
      gateway_callback = false
      extra_redirect_uris = [
        "https://share.${var.domain}/oauth-callback",
      ]
    }

    outline = {
      display_name = "Outline"
      description  = "Wiki and knowledge base."
      hostnames    = ["outline.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/outline.svg"
      groups       = ["outline"]
      # Outline matches an invited user to a login only when email_verified is true.
      email_verified = true
      # Outline makes a user record per login, keyed on `sub`.
      sub_mode                   = "user_username"
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://outline.${var.domain}/auth/oidc.callback",
      ]
    }

    # No components/oidc: GitHub posts webhooks to the same host.
    kritika = {
      display_name = "kritika"
      description  = "AI pull request reviews."
      hostnames    = ["kritika.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/github.svg"
      # Also what kritika's roleMappingExpr maps to admin.
      groups = ["home-ops"]
      # kritika takes preferred_username, name and email from the id token
      # alone; only the roles claim also reads userinfo.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://kritika.${var.domain}/auth/callback/oidc",
      ]
    }

    # No components/oidc: the TV and Jellyfin-compatible apps cannot follow a
    # gateway redirect, so Silo signs in through its OIDC plugin.
    silo = {
      display_name = "Silo"
      app_group    = "media"
      description  = "Movies and series."
      hostnames    = ["silo.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/Silo-Server/silo-server@main/assets/icon.png"
      # silo-admin is also the plugin's admin_groups.
      groups = ["silo", "silo-admin"]
      # The plugin reads groups and profile claims from the id token.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://silo.${var.domain}/api/v2/auth/oauth/callback",
      ]
    }

    # No components/oidc: Miru signs in through its own OIDC, and its PWA
    # cannot follow a gateway redirect.
    miru = {
      display_name = "Miru"
      app_group    = "media"
      description  = "Playback statistics for Silo."
      hostnames    = ["miru.${var.domain}"]
      icon         = "https://raw.githubusercontent.com/hononeko/miru/main/web/static/favicon.svg"
      # silo-admin is also Miru's OIDC_ADMIN_GROUPS, silo its OIDC_USER_GROUPS.
      groups = ["silo", "silo-admin"]
      # Miru reads the groups claim from the id token.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://miru.${var.domain}/api/v1/auth/oidc/callback",
      ]
    }

    # No components/oidc: SoulSync runs its own OIDC sign-in, configured in its
    # UI from the soulsync-oidc Secret.
    soulsync = {
      display_name = "SoulSync"
      app_group    = "media"
      description  = "Music downloads and playlist sync."
      hostnames    = ["soulsync.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/png/soulsync.png"
      # Who gets in. SoulSync maps no group to a role: admin is the profile the
      # admin connects by hand, and sign-ups are request-only unless allowed.
      groups = ["soulsync", "soulsync-admin"]
      # SoulSync reads preferred_username and groups from the id token.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://soulsync.${var.domain}/api/auth/oidc/callback",
      ]
    }

    # SFTPGo's web client over the whole media volume; it signs in through its
    # own OIDC. Every account it creates has full read/write on /media.
    "media-files" = {
      display_name = "Media Files"
      app_group    = "media"
      description  = "Browse and manage the media library."
      hostnames    = ["media-files.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/sftpgo.svg"
      groups       = ["home-ops"]
      # SFTPGo reads preferred_username from the id token only.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://media-files.${var.domain}/web/oidc/redirect",
      ]
    }

    # Only a dashboard tile. No components/oidc: Subsonic apps cannot follow a
    # gateway redirect, and Navidrome has no OIDC, so it keeps its own login.
    navidrome = {
      display_name     = "Navidrome"
      app_group        = "media"
      description      = "Music streaming."
      hostnames        = ["navidrome.${var.domain}"]
      icon             = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/navidrome.svg"
      groups           = ["soulsync", "soulsync-admin"]
      gateway_callback = false
    }

    oxicloud = {
      display_name = "OxiCloud"
      description  = "Files, calendars and contacts."
      hostnames    = ["oc.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/oxicloud.svg"
      # oxicloud-admin is also OXICLOUD_OIDC_ADMIN_GROUPS.
      groups = ["oxicloud", "oxicloud-admin"]
      # OxiCloud links an existing account by email only when email_verified is true.
      email_verified = true
      # OxiCloud reads groups from the id token for the admin role.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://oc.${var.domain}/api/auth/oidc/callback",
      ]
    }

    nametag = {
      display_name = "Nametag"
      description  = "People, relationships and reminders."
      hostnames    = ["nametag.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/nametag.svg"
      groups       = ["nametag"]
      # Nametag links a login to an existing account by email only when
      # email_verified is true.
      email_verified = true
      # Nametag links an account to `sub` once, so it only has to be stable.
      gateway_callback = false
      extra_redirect_uris = [
        "https://nametag.${var.domain}/api/auth/callback/oidc",
      ]
    }

    grimoire = {
      display_name = "Grimoire"
      description  = "TTRPG library and campaigns."
      hostnames    = ["grimoire.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/grimoire.svg"
      # Role and permissions come from these groups' attributes, not their names.
      groups = ["grimoire", "grimoire-dm", "grimoire-admin"]
      # Grimoire links an account to `sub` once, so it only has to be stable.
      gateway_callback = false
      extra_redirect_uris = [
        "https://grimoire.${var.domain}/api/auth/openid/callback",
      ]
    }

    # Quoted: an HCL object key cannot carry a hyphen unquoted.
    "grimoire-sftpgo" = {
      display_name = "Grimoire Files"
      description  = "Upload and organise the Grimoire library."
      hostnames    = ["grimoire-files.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/sftpgo.svg"
      # Players browse through Grimoire itself.
      groups = ["grimoire-dm", "grimoire-admin"]
      # SFTPGo reads preferred_username and grimoire_role from the id token only.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://grimoire-files.${var.domain}/web/oidc/redirect",
      ]
    }

    # Delegated authentication for the homeserver: Matrix clients do OAuth
    # against continuwuity, which sends the user on to here.
    continuwuity = {
      display_name = "Matrix"
      description  = "Chat, through Sable."
      # Only the tile's launch URL with gateway_callback off, so it opens the
      # web client; the redirect URI below is on matrix.
      hostnames = ["chat.${var.domain}"]
      icon      = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/matrix.svg"
      groups    = ["matrix"]
      # sub_mode left at hashed_user_id: continuwuity links an account to `sub`
      # once and keys the localpart on preferred_username, so `sub` only has to
      # be stable - and this one survives a username change.
      #
      # continuwuity reads preferred_username and name out of the id token.
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://matrix.${var.domain}/_continuwuity/oidc/complete",
      ]
    }

    # Quoted: an HCL object key cannot carry a hyphen unquoted. The key is also
    # the client_id the app is configured with, home-ops-garage-ui.
    "garage-ui" = {
      display_name = "Garage"
      description  = "S3 object store administration."
      hostnames    = ["garage.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/garage.svg"
      # Also what role_attribute_path/admin_role match on: authentik returns
      # group names in the `groups` claim of the profile scope, and garage-ui
      # promotes a member to cluster admin from it.
      groups           = ["home-ops"]
      gateway_callback = false
      extra_redirect_uris = [
        "https://garage.${var.domain}/auth/oidc/callback",
      ]
    }

    # No components/oidc: HA runs its own OIDC via the auth_oidc integration.
    "home-assistant" = {
      display_name = "Home Assistant"
      description  = "Home automation."
      hostnames    = ["ha.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/home-assistant.svg"
      # home-assistant-admin is also roles.admin in HA.
      groups           = ["home-assistant", "home-assistant-admin"]
      gateway_callback = false
      extra_redirect_uris = [
        "https://ha.${var.domain}/auth/oidc/callback",
      ]
    }

    # No components/oidc: grafana-operator drives Grafana's HTTP API with basic
    # auth, and an oauth2 filter in front of it would 302 every reconcile.
    grafana = {
      display_name = "Grafana"
      description  = "Metrics, logs and alerting dashboards."
      hostnames    = ["grafana.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/grafana.svg"
      # The admin UIs' group. Every member maps to Grafana's Admin role - see
      # role_attribute_path in the Grafana CR.
      groups = ["home-ops"]
      # Grafana makes a user record per login and reads role claims itself.
      sub_mode                   = "user_username"
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://grafana.${var.domain}/login/generic_oauth",
      ]
    }

    # ── the LAN services proxied through external-services ────────────────────
    # Each pairs with a SecurityPolicy in
    # kubernetes/apps/network/external-services/app/oidc.yaml.
    code = {
      display_name = "Code"
      description  = "code-server on the NAS."
      hostnames    = ["code.${var.domain}"]
      # code-server is VS Code in a browser; selfh.st has no own mark for it.
      icon   = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/visual-studio-code.svg"
      groups = ["home-ops"]
    }
    duplicacy = {
      display_name = "Duplicacy"
      description  = "Backup console."
      hostnames    = ["backup.${var.domain}"]
      # Vendor logo: selfh.st has duplicati, a different product.
      icon   = "https://duplicacy.com/img/duplicacy.png"
      groups = ["home-ops"]
    }
    oni = {
      display_name = "Oni"
      hostnames    = ["oni.${var.domain}"]
      # 192.168.0.200:5000 is Synology DSM.
      icon                       = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/synology.svg"
      groups                     = ["home-ops"]
      sub_mode                   = "user_username"
      include_claims_in_id_token = true
      gateway_callback           = false
      extra_redirect_uris = [
        "https://oni.${var.domain}/oauth2/callback",
        "https://oni.${var.domain}",
      ]
    }
    openspeedtest = {
      display_name = "OpenSpeedTest"
      hostnames    = ["ost.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/openspeedtest.svg"
      groups       = ["home-ops"]
    }
    scrutiny = {
      display_name = "Scrutiny"
      description  = "Disk SMART monitoring."
      hostnames    = ["scrutiny.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/scrutiny.svg"
      groups       = ["home-ops"]
    }
    unbalanced = {
      display_name = "Unbalanced"
      hostnames    = ["unbalanced.${var.domain}"]
      # An Unraid plugin, so it borrows the Unraid mark.
      icon   = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/unraid.svg"
      groups = ["home-ops"]
    }
    unraid = {
      display_name = "Unraid"
      description  = "NAS administration."
      hostnames    = ["unraid.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/unraid.svg"
      groups       = ["home-ops"]
    }

    gatus = {
      display_name = "Gatus"
      description  = "Uptime and status dashboard."
      hostnames    = ["gatus.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/gatus.svg"
      groups       = ["home-ops"]
    }

    # Not a UI: the identity gatus probes WITH, as opposed to the one above,
    # which is how a human reaches the dashboard. A separate provider because
    # authentik scopes iss and aud per provider, and every protected app's
    # SecurityPolicy trusts exactly this one - so a token minted here opens all
    # of them, and nothing else may be able to mint one.
    #
    # No browser flow ever runs against it, so no redirect URIs.
    #
    # groups is deliberately EMPTY, the one place where the warning on the
    # module's `groups` variable is the intent rather than an accident. The
    # identity is the home-ops-gatus-probe service account, whose app password
    # is held in SOPS beside the app; with no bindings the token request passes
    # on AppAccessWithoutBindings and that password is the whole gate. Binding a
    # group instead would mean a data lookup of an account terraform does not
    # own, and would break the moment it is recreated.
    #
    # The service account itself is NOT managed here: authentik's token API
    # forces a new token onto the calling user unless that caller is a superuser
    # (core/api/tokens.py, perform_create) and then refuses any later change of
    # owner, so `authentik_token` cannot mint one for somebody else. It is
    # created once through POST /core/users/service_account/, which writes the
    # Token through the ORM and takes expiring: false.
    #
    # The client_id half still comes from this provider, and its client_secret,
    # written to the gatus-probe-oidc Secret by the module, is deliberately left
    # unused - presenting it would work too, but it would authenticate as an
    # account authentik generates rather than as a named one.
    #
    # Quoted: an HCL object key cannot carry a hyphen unquoted.
    "gatus-probe" = {
      display_name       = "Gatus probe"
      description        = "Machine identity the uptime probes authenticate with."
      hostnames          = ["gatus.${var.domain}"]
      groups             = []
      gateway_callback   = false
      client_credentials = true
      # Nothing to click: no browser flow, and the hostname is the human app's.
      hidden = true
    }

    # ── the cluster's own admin UIs ───────────────────────────────────────────
    # Each pairs with the components/oidc component in the app's own tree. All
    # of them stay on envoy-internal, so authentik is the only auth they have -
    # their built-in logins were removed once these existed. rook is the one
    # exception: see its entry.
    flux = {
      display_name = "Flux"
      description  = "GitOps control plane."
      hostnames    = ["flux.${var.domain}"]
      # selfh.st carries no flux mark; this is the CNCF project artwork.
      icon   = "https://raw.githubusercontent.com/cncf/artwork/main/projects/flux/icon/color/flux-icon-color.svg"
      groups = ["home-ops"]
    }
    kguardian = {
      display_name = "kguardian"
      description  = "Observed pod traffic and generated network policies."
      hostnames    = ["kguardian.${var.domain}"]
      # selfh.st carries no kguardian mark; this is the project's own logo. Not
      # its favicon.svg: that one pins width/height to 24px and renders tiny.
      icon   = "https://cdn.jsdelivr.net/gh/kguardian-dev/kguardian@main/docs/logo/dark.png"
      groups = ["home-ops"]
    }
    # kopiur's own console. It reads no identity from the gateway, so this group
    # is the only thing deciding who acts as its single anonymous user.
    kopiur = {
      display_name = "Kopiur"
      description  = "Backup operator console."
      hostnames    = ["kopiur.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/kopia.svg"
      groups       = ["home-ops"]
    }
    # The Zigbee frontend; no auth of its own.
    zigbee2mqtt = {
      display_name = "Zigbee2MQTT"
      description  = "Zigbee network administration."
      hostnames    = ["z2m.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/zigbee2mqtt.svg"
      groups       = ["home-ops"]
    }
    # Apple TV sideloading; no auth of its own, and it holds an Apple ID session.
    atvloadly = {
      display_name = "atvloadly"
      description  = "Apple TV sideloading."
      hostnames    = ["atv.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/apple-tv.svg"
      groups       = ["home-ops"]
    }
    # ── the media stack ───────────────────────────────────────────────────────
    # Each pairs with the components/oidc component in kubernetes/apps/media.
    # The apps run with their own auth off, so this is their only login.
    sonarr = {
      display_name = "Sonarr"
      app_group    = "media"
      description  = "TV series."
      hostnames    = ["sonarr.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/sonarr.svg"
      groups       = ["home-ops"]
    }
    radarr = {
      display_name = "Radarr"
      app_group    = "media"
      description  = "Movies."
      hostnames    = ["radarr.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/radarr.svg"
      groups       = ["home-ops"]
    }
    slskd = {
      display_name = "slskd"
      app_group    = "media"
      description  = "Soulseek client."
      hostnames    = ["slskd.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/slskd.svg"
      groups       = ["home-ops"]
    }
    prowlarr = {
      display_name = "Prowlarr"
      app_group    = "media"
      description  = "Indexers."
      hostnames    = ["prowlarr.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/prowlarr.svg"
      groups       = ["home-ops"]
    }
    dispatcharr = {
      display_name = "Dispatcharr"
      app_group    = "media"
      description  = "Live TV playlists and guides."
      hostnames    = ["dispatcharr.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/dispatcharr.svg"
      groups       = ["home-ops"]
      # Envoy reads preferred_username out of the id token and hands it to
      # Dispatcharr's reverse proxy auth. See apps/media/dispatcharr.
      include_claims_in_id_token = true
    }
    bazarr = {
      display_name = "Bazarr"
      app_group    = "media"
      description  = "Subtitles."
      hostnames    = ["bazarr.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/bazarr.svg"
      groups       = ["home-ops"]
    }
    qbittorrent = {
      display_name = "qBittorrent"
      app_group    = "media"
      description  = "Torrent client."
      hostnames    = ["qbittorrent.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/qbittorrent.svg"
      groups       = ["home-ops"]
    }
    sabnzbd = {
      display_name = "SABnzbd"
      app_group    = "media"
      description  = "Usenet client."
      hostnames    = ["sabnzbd.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/sabnzbd.svg"
      groups       = ["home-ops"]
    }
    autobrr = {
      display_name = "autobrr"
      app_group    = "media"
      description  = "IRC announce automation."
      hostnames    = ["autobrr.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/autobrr.svg"
      groups       = ["home-ops"]
    }
    qui = {
      display_name = "qui"
      app_group    = "media"
      description  = "qBittorrent dashboard."
      hostnames    = ["qui.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/qui.svg"
      groups       = ["home-ops"]
    }

    # The ceph dashboard keeps its own admin password as break-glass: while its
    # OAuth2 SSO is on, local login is broken, so recovering from an authentik
    # outage means `ceph dashboard sso disable` first.
    rook = {
      display_name = "Ceph"
      description  = "Storage cluster administration."
      hostnames    = ["rook.${var.domain}"]
      icon         = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/ceph.svg"
      groups       = ["home-ops"]
      # The dashboard creates a user record per login, named after `sub` - a
      # hashed_user_id would be a hex blob in the user list and in the audit log.
      sub_mode = "user_username"
      # It builds a user record out of name and email, and envoy forwards it the
      # ACCESS token - which authentik fills from the same IDToken builder, so
      # this flag is what puts those claims in there rather than only behind
      # userinfo. Its roles come from the roles_path in the rook-ceph-sso Job.
      include_claims_in_id_token = true
    }
  }

  group_ids = { for k, g in authentik_group.this : k => g.id }
}
