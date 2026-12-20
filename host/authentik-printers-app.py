# Create the authentik proxy provider + application for the CUPS web UI and attach it to the
# embedded outpost. Run inside the authentik server container (authentik 2026.x):
#
#   docker compose exec -T -e EXTERNAL_HOST=https://print.example.com -e ALLOWED_GROUP="Printer Admins" \
#       server ak shell < host/authentik-printers-app.py
#
# Optional: APP_NAME (default Printers), APP_SLUG (default printers),
#           AUTHZ_FLOW (default default-provider-authorization-implicit-consent),
#           INVALIDATION_FLOW (default default-provider-invalidation-flow).
# Safe to re-run: existing objects are left alone.
import os

from django.db import transaction

from authentik.core.models import Application, Group
from authentik.flows.models import Flow
from authentik.outposts.models import Outpost
from authentik.policies.models import PolicyBinding
from authentik.providers.proxy.models import ProxyMode, ProxyProvider

external_host = os.environ["EXTERNAL_HOST"].rstrip("/")
group_name = os.environ["ALLOWED_GROUP"]
name = os.environ.get("APP_NAME", "Printers")
slug = os.environ.get("APP_SLUG", "printers")

with transaction.atomic():
    provider = ProxyProvider.objects.filter(name=name).first()
    if provider is None:
        provider = ProxyProvider(
            name=name,
            authorization_flow=Flow.objects.get(
                slug=os.environ.get("AUTHZ_FLOW", "default-provider-authorization-implicit-consent")),
            invalidation_flow=Flow.objects.get(
                slug=os.environ.get("INVALIDATION_FLOW", "default-provider-invalidation-flow")),
            external_host=external_host,
            mode=ProxyMode.FORWARD_SINGLE,
        )
        provider.save()              # must exist before set_oauth_defaults (it sets many-to-many fields)
        provider.set_oauth_defaults()
        provider.save()
        print("created provider", provider.pk)
    app, created = Application.objects.get_or_create(
        slug=slug, defaults={"name": name, "provider": provider, "meta_launch_url": external_host + "/"})
    print("created application" if created else "application exists", app.slug)
    group = Group.objects.get(name=group_name)
    if not PolicyBinding.objects.filter(target=app, group=group).exists():
        PolicyBinding.objects.create(target=app, group=group, order=0, enabled=True)
        print("bound application to group", group_name)
    outpost = Outpost.objects.get(managed="goauthentik.io/outposts/embedded")
    outpost.providers.add(provider)
    outpost.save()
    print("embedded outpost providers:", [p.name for p in outpost.providers.all()])
