# Monica CardDAV UID Fix

Fixes the duplicate contacts bug in [Monica CRM](https://github.com/monicahq/monica) when syncing via CardDAV from iOS or macOS.

Tested on **Monica v4.1.2** (`monica:latest` Docker image). Should work on v4.x.

## The problem

When you add or edit a contact on iOS/macOS and it syncs to Monica via CardDAV, Monica creates a duplicate contact. Every sync cycle can produce more duplicates.

## Root cause

There are three bugs in Monica's CardDAV server implementation:

### 1. iOS PUT URI differs from vCard UID

When iOS creates a contact via CardDAV, it sends a PUT request like:

```
PUT /dav/addressbooks/user@example.com/contacts/F1C1AC8B-65CC-4808-BD6A-88F31AF4CFF2.vcf
```

But the vCard body inside the request contains a **different** UID:

```
UID:FE6BEF20-4772-49DD-93EF-2303AC57203B
```

Monica stores the vCard body UID (`FE6BEF20...`) as the contact's UUID. When iOS later asks "what changed since my last sync?", Monica returns the resource as `FE6BEF20...vcf`. iOS doesn't recognise this URI — it expected `F1C1AC8B...vcf` — so it treats it as a new contact, creating a duplicate.

### 2. `Uuid::isValid()` rejects non-standard UIDs

Monica uses `Ramsey\Uuid\Uuid::isValid()` to validate UIDs, which only accepts RFC 4122 UUIDs. Some clients (e.g. older Android apps, Thunderbird) generate non-standard UID formats like `ABPerson:ABC-123`. Monica silently replaces these with a server-generated UUID, breaking the sync loop.

Additionally, the `contacts.uuid` column is `CHAR(36)`, which truncates any UID longer than 36 characters.

### 3. Editing a contact creates a duplicate instead of updating

In `ImportVCard::importGeneralInformation()`, the logic to decide between updating and creating is:

```php
if ($contact !== null && $contactData !== $original) {
    $contact = app(UpdateContact::class)->execute($contactData);
} else {
    $contact = app(CreateContact::class)->execute($contactData);
}
```

When you edit only fields like email, phone, or notes (not name/gender/birthday), `$contactData` equals `$original` — so even though the contact exists, the `else` branch runs and creates a new contact. This was [identified by @FranPregernik](https://github.com/monicahq/monica/issues/6175#issuecomment-1367131522) but never fixed upstream.

## What the fix does

Five changes across four files + a DB schema change:

1. **`UpdateVCard.php`** — After importing a vCard, overrides the stored UUID with the UUID from the CardDAV PUT URI. The resource URI is authoritative, not the vCard body UID.

2. **`ImportVCard.php`** — Removes `Uuid::isValid()` check from UID import, accepts any non-empty UID. Removes dead `makeUuid()` method. Fixes `existingUuid()` to do direct UUID lookup. Fixes `importGeneralInformation()` to not create a new contact when an existing contact is edited but only non-general fields changed.

3. **`CreateContact.php`** — Removes `Uuid::isValid()` gate so contacts can be created with any UID string.

4. **`UpdateContact.php`** — Removes `Uuid::isValid()` gate so contacts can be updated with any UID string.

5. **DB schema** — Changes `contacts.uuid` from `CHAR(36)` to `VARCHAR(255)` to accommodate non-standard UIDs.

## How to apply

### Prerequisites

- Monica running in Docker (the standard setup)
- `docker` and `curl` available on the host
- Your Monica database password

### Apply

```bash
git clone https://github.com/andylobban/monica-carddav-uid-fix.git
cd monica-carddav-uid-fix

# Set your DB password and any non-default container names
export MONICA_DB_PASS="your-database-password"
# export MONICA_CONTAINER="monica"       # default
# export MONICA_DB_CONTAINER="monica-db" # default
# export MONICA_URL="http://127.0.0.1:8080"  # default

bash apply-patches.sh
```

The script is idempotent — safe to run multiple times.

### After Monica updates

The PHP patches live inside the Docker image, so they'll be overwritten if the container is recreated (e.g. `docker-compose pull && docker-compose up -d`). The DB schema change persists.

After updating Monica, re-run `apply-patches.sh`. Before re-applying, you may want to diff the new upstream files against the patches to check for conflicts:

```bash
# Compare upstream vs patched
docker cp monica:/var/www/html/app/Jobs/Dav/UpdateVCard.php /tmp/upstream-UpdateVCard.php
diff /tmp/upstream-UpdateVCard.php patches/UpdateVCard.php
```

### Fixing existing duplicates

If you already have duplicates, you'll need to manually merge or delete them in Monica's web UI. To prevent them from reappearing, ensure the contact's UUID matches what your client expects (the URI it uses for PUT requests). Check your web server's access logs for the PUT URIs.

## Related issues

- [monicahq/monica#6073](https://github.com/monicahq/monica/issues/6073) — Duplicate contacts appearing on my iOS Phone
- [monicahq/monica#6175](https://github.com/monicahq/monica/issues/6175) — Monica creating duplicate contacts
- [monicahq/monica#4240](https://github.com/monicahq/monica/issues/4240) — Doesn't work with MacOS Contacts app
- [monicahq/monica#3837](https://github.com/monicahq/monica/issues/3837) — CardDAV - Deleting, Editing and Creating Cards on macOS and iOS

## File locations

The patched files replace these inside the Monica container:

| Patch file | Container path |
|---|---|
| `patches/UpdateVCard.php` | `/var/www/html/app/Jobs/Dav/UpdateVCard.php` |
| `patches/ImportVCard.php` | `/var/www/html/app/Services/VCard/ImportVCard.php` |
| `patches/CreateContact.php` | `/var/www/html/app/Services/Contact/Contact/CreateContact.php` |
| `patches/UpdateContact.php` | `/var/www/html/app/Services/Contact/Contact/UpdateContact.php` |
