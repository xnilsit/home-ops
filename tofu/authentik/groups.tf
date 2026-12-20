locals {
  # name => attributes. The keys are what toset() produced before, so switching
  # from a list is an in-place change rather than a replacement.
  groups = {
    "home-ops" = {}
    # The DEFAULT quota, in GiB, which is the unit Immich's claim expects. An
    # immich_quota attribute on a user overrides it - see property-mappings.tf.
    "immich" = { immich_quota = 50 }
    # Access to TREK, and separately the group TREK maps to its admin role via
    # OIDC_ADMIN_VALUE. Both are bound to the application, so either one alone
    # gets a user in.
    "trek"       = {}
    "trek-admin" = {}
    # Home Assistant login; the -admin one maps to HA's admin role.
    "home-assistant"       = {}
    "home-assistant-admin" = {}
    # DVinyl login; the -admin one maps to its instance admin.
    "dvinyl-user"  = {}
    "dvinyl-admin" = {}
    # Gokapi login; members get a regular Gokapi user on first login.
    "gokapi" = {}
    # Outline login; members join the workspace on first login.
    "outline" = {}
    # OxiCloud login; the -admin one maps to OxiCloud's admin role.
    "oxicloud"       = {}
    "oxicloud-admin" = {}
    # Nametag login; Nametag has no admin role to map a second group to.
    "nametag" = {}
    # Silo login; the -admin one maps to Silo's admin role.
    "silo"       = {}
    "silo-admin" = {}
    # SoulSync login, and the Navidrome tile. SoulSync has no group-to-role
    # mapping, so -admin only marks who should be made admin by hand.
    "soulsync"       = {}
    "soulsync-admin" = {}
    # Matrix login; members get @<username> on the homeserver on first login.
    "matrix" = {}
    # Grimoire login. `grimoire` is the role and permissions object the
    # grimoire_* scopes in property-mappings.tf hand out; the highest role wins.
    "grimoire" = {
      grimoire = { role = "player", permissions = { viewNSFW = false, campaignAccess = true, apiKeys = false } }
    }
    "grimoire-dm" = {
      grimoire = { role = "gm", permissions = { viewNSFW = true, campaignAccess = true, apiKeys = true } }
    }
    "grimoire-admin" = {
      grimoire = { role = "admin", permissions = { viewNSFW = true, campaignAccess = true, apiKeys = true } }
    }
  }
}

resource "authentik_group" "this" {
  for_each = local.groups

  name       = each.key
  attributes = length(each.value) > 0 ? jsonencode(each.value) : null

  # `users` deliberately unset. It is Optional+Computed, so membership stays
  # whatever the UI or an LDAP source set, and an apply never empties it.
}
