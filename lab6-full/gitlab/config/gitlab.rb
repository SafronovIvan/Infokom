external_url 'https://gitlab.local'

nginx['listen_port']  = 80
nginx['listen_https'] = false
letsencrypt['enable'] = false

nginx['proxy_set_headers'] = {
  "X-Forwarded-Proto" => "https",
  "X-Forwarded-Ssl"   => "on",
  "Host"              => "$http_host"
}

redis['enable']              = false
gitlab_rails['redis_host']   = 'redis'
gitlab_rails['redis_port']   = 6379

postgresql['enable'] = false
gitlab_rails['db_adapter']  = 'postgresql'
gitlab_rails['db_host']     = 'postgres'
gitlab_rails['db_port']     = 5432
gitlab_rails['db_username'] = 'postgres'
gitlab_rails['db_password'] = ENV['POSTGRES_PASSWORD']
gitlab_rails['db_database'] = 'gitlabhq_production'

prometheus_monitoring['enable'] = false
puma['worker_processes'] = 2

registry_external_url 'https://gitlab.local:5050'
registry_nginx['listen_port']  = 5050
registry_nginx['listen_https'] = false

gitlab_rails['omniauth_enabled']                  = true
gitlab_rails['omniauth_allow_single_sign_on']     = ['openid_connect']
gitlab_rails['omniauth_block_auto_created_users'] = false
gitlab_rails['omniauth_auto_link_user']           = ['openid_connect']
gitlab_rails['omniauth_providers'] = [
  {
    name: "openid_connect",
    label: "Keycloak",
    args: {
      name: "openid_connect",
      strategy_class: "OmniAuth::Strategies::OpenIDConnect", # <--- ДОБАВИТЬ
      scope: ["openid", "profile", "email"],
      response_type: "code",
      issuer: "https://keycloak.local/realms/lab6",
      discovery: false,
      client_auth_method: "query",
      uid_field: "preferred_username",
      pkce: true, # <--- ДОБАВИТЬ
      client_options: {
        identifier: "gitlab",
        secret: ENV['GITLAB_OIDC_CLIENT_SECRET'],
        redirect_uri: "https://gitlab.local/users/auth/openid_connect/callback",
        authorization_endpoint: "https://keycloak.local/realms/lab6/protocol/openid-connect/auth",
        token_endpoint: "https://keycloak.local/realms/lab6/protocol/openid-connect/token",
        userinfo_endpoint: "https://keycloak.local/realms/lab6/protocol/openid-connect/userinfo",
        jwks_uri: "https://keycloak.local/realms/lab6/protocol/openid-connect/certs",
        ssl: { verify: false }
      }
    }
  }
]

gitlab_rails['initial_root_password'] = ENV['GITLAB_ROOT_PASSWORD']