# Square Terminal Plugin for Koha

[![CI](https://github.com/bywatersolutions/koha-plugin-square-terminal/actions/workflows/main.yml/badge.svg)](https://github.com/bywatersolutions/koha-plugin-square-terminal/actions/workflows/main.yml)
[![GitHub release (latest by date)](https://img.shields.io/github/v/release/bywatersolutions/koha-plugin-square-terminal)](https://github.com/bywatersolutions/koha-plugin-square-terminal/releases)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](https://www.gnu.org/licenses/gpl-3.0)

The Square Terminal Plugin integrates Koha's staff interface with Square. Libraries can use a Square Terminal to collect card-present payments for patron charges and point-of-sale purchases. The plugin also includes an optional cash payment synchronization feature that records eligible cash payments already collected in Koha in Square.

This manual covers installation, Square account preparation, backend device pairing, staff workflows, cash synchronization, reconciliation, troubleshooting, and development.

> **Release and environment notice:** This manual describes the cash synchronization functionality introduced for version 1.2.0. Cash synchronization supports Sandbox and explicitly authorized Production environments. Production cash submissions require both saved administrator authorization and an explicit command-line authorization option. Verify the installed release before enabling these features.

## Table of contents

- [1. Overview and terminology](#1-overview-and-terminology)
- [2. Requirements and responsibilities](#2-requirements-and-responsibilities)
- [3. Install or upgrade the plugin](#3-install-or-upgrade-the-plugin)
- [4. Prepare Koha](#4-prepare-koha)
- [5. Prepare Square](#5-prepare-square)
- [6. Backend setup and physical Terminal pairing](#6-backend-setup-and-physical-terminal-pairing)
- [7. Configure the plugin](#7-configure-the-plugin)
- [8. Collect card payments](#8-collect-card-payments)
- [9. Cash payment synchronization](#9-cash-payment-synchronization)
- [10. Command-line synchronization worker](#10-command-line-synchronization-worker)
- [11. Reconciliation and recovery](#11-reconciliation-and-recovery)
- [12. Backend diagnostics](#12-backend-diagnostics)
- [13. Sandbox acceptance testing](#13-sandbox-acceptance-testing)
- [14. Troubleshooting](#14-troubleshooting)
- [15. Technical reference](#15-technical-reference)
- [16. Development and releases](#16-development-and-releases)
- [17. References](#17-references)
- [18. Author and license](#18-author-and-license)

## 1. Overview and terminology

### Payment workflows

| Workflow | Where payment is collected | How Square is involved | Koha payment type |
| --- | --- | --- | --- |
| Patron card payment | Physical Square Terminal, initiated from the patron's account in Koha | Terminal API checkout; Koha records and applies the verified result | `CREDITCARD` |
| POS card purchase | Physical Square Terminal, initiated from Koha POS | Terminal API checkout; Koha submits the usual POS form after validation | `CREDITCARD` |
| Patron cash payment | Cash handed to library staff; recorded using the ordinary Koha payment form | Optional worker records the existing cash transaction through the Payments API | `CASH` |
| POS cash purchase | Cash handed to library staff; recorded using the ordinary Koha POS form | Optional worker records the existing cash transaction through the Payments API | `CASH` |

Card-present payments require a paired Terminal (or a supported simulator for Sandbox testing). Cash synchronization does not require a Terminal, does not charge a card, and does not move money from a customer's bank account. Staff do not use **Pay via Square** when accepting cash.

Koha remains the source of the patron account, outstanding charges, purchases, and register assignments. Square records the associated payment on its side. Neither workflow creates a general-purpose two-way accounting integration.

### Important identifiers

| Identifier | Meaning | Where it is used |
| --- | --- | --- |
| Koha library code | Koha branch identifier | Register ownership and staff workflows |
| Koha register ID | Numeric primary key of a Koha cash register | Both types of mapping |
| Square location ID | Identifier of a business location in a Square account | Cash payment reporting and physical device pairing |
| Square device ID | Identifier of an API-connected Terminal | Terminal checkout routing |
| Square device code | Temporary sign-in code for pairing a physical Terminal | Entered on the hardware during setup |
| Square device code ID | Identifier of the pairing request | Used to retrieve pairing status |
| Square checkout ID | Identifier of a Terminal checkout request | Polling, dismissal, and card payment finalization |
| Square payment ID | Identifier of a payment recorded by Square | Payment verification and reconciliation |
| Koha accountline ID | Identifier of a Koha financial transaction | Cash eligibility, audit references, and patron payment application |
| Idempotency key | Unique identifier of a particular API request | Duplicate-request protection |

A device code, a device ID, and a location ID are not interchangeable. A Square location can represent multiple Koha registers. A register can have a card Terminal assignment, a cash location assignment, both, or neither.

### Features and limits

- Pay individual or multiple selected patron charges, including supported partial payments.
- Route card checkout requests to the default Terminal for the selected Koha register.
- Display checkout progress and validate successful transactions before recording them in Koha.
- Use the native POS workflow after card checkout succeeds.
- Discover Square devices and active locations and configure mappings from the staff interface.
- Queue eligible cash accountlines, preserve a durable submission history, and prevent automatic repeat submissions.
- Pause cash submissions while continuing to collect and queue cash in Koha, or stop submissions independently with emergency controls.
- Review cash synchronization totals, history, and discrepancies.

The cash feature currently supports USD in Sandbox and explicitly authorized Production environments. It does not automatically import historical transactions, synchronize refunds or reversals, reproduce POS item-level details, or retry uncertain submissions. The cash ledger does not track the existing Terminal card workflow.

## 2. Requirements and responsibilities

### Requirements

- Koha 25.11 or later, as specified by the original plugin documentation. Confirm the minimum version declared by the target release and verify compatibility in staging before installation.
- Koha plugins enabled and permission to install/configure this plugin.
- Existing Koha libraries and active cash registers.
- A Square account and application with access to the appropriate environment and APIs.
- A Square access token for the chosen environment.
- Network access from the Koha server to Square's HTTPS API.
- For card payments, a supported Square Terminal paired to the application in Production, or an appropriate Square Sandbox simulator.
- For webhooks, an HTTPS endpoint reachable by Square and the subscription signature key.
- For cash synchronization, a compatible USD location, the installed cash synchronization database table, the matching worker script, and a Koha-aware command-line environment.

Cash synchronization does not require the purchase or pairing of additional hardware.

### Who completes each part?

| Task | Responsible role |
| --- | --- |
| Obtain Square account access, select locations and authorize application | Library's Square administrator |
| Confirm Koha compatibility, enable plugins, install KPZ, arrange network access | Systems administrator or hosting provider |
| Create and pair device codes when hardware is not yet connected | Authorized Square administrator and Systems, with staff at the Terminal |
| Set up Koha registers, payment types and plugin mappings | Koha administrator |
| Collect payments and confirm receipts | Circulation or POS staff |
| Deploy/monitor the cash worker, manage logs and reconcile uncertain outcomes | Systems and authorized finance/support staff |

Do not share access tokens, signature keys, or temporary pairing codes in ordinary tickets, email threads, screenshots, source code, or public documentation. An authorized administrator should enter secrets directly using the approved secure process.

## 3. Install or upgrade the plugin

### Enable Koha plugins

On a package-based Koha installation, Systems should verify the instance's Koha configuration (commonly `/etc/koha/sites/INSTANCE/koha-conf.xml`) contains:

```xml
<enable_plugins>1</enable_plugins>
```

Confirm the configured plugin directory and that the Koha service account can access it. Do not replace the rest of the XML configuration. Use the hosting provider's normal configuration management and restart/reload procedure when necessary.

### Install a release

1. Obtain the approved `.kpz` asset from the [GitHub Releases page](https://github.com/bywatersolutions/koha-plugin-square-terminal/releases).
2. In the staff interface, navigate to **Administration > Plugins** (Manage plugins).
3. Upload/install the KPZ using an authorized account, if uploads are permitted by the hosting provider.
4. Enable the plugin if necessary and open its configuration page.
5. Confirm the plugin is loaded, the REST routes work, and the relevant staff screens display the Square payment option.
6. Complete the Koha and Square setup below before processing any payments.

For managed hosting where uploads are restricted, request installation from the hosting provider instead of bypassing the restriction.

### Upgrade or remove an installation

Back up the Koha database, existing plugin configuration, payment history, and the exact release before making changes. Treat backups as sensitive because plugin settings include credentials.

For a cash-enabled installation, coordinate with finance and Systems, pause submissions, stop affected register activity where configuration changes are needed, and account for outstanding submissions before upgrading. Stop any scheduled worker during deployment. Install the matching release and verify the schema, mappings, controls, and dry-run output before restarting the worker.

The plugin's install and upgrade methods create the cash ledger table when needed and add the configuration fingerprint column to older versions of that table. Do not manually recreate or truncate the table. Do not assume uninstall/reinstall preserves data: plugin removal and host cleanup behavior can differ. Preserve the ledger and reconcile prior payments before removal.

## 4. Prepare Koha

### System preferences

Search for the following in **Administration > Global system preferences**.

| Preference | Setting / purpose |
| --- | --- |
| `UseCashRegisters` | Enable to associate payments with Koha cash registers. |
| `EnablePointOfSale` | Enable if the library uses the POS module. Patron payments do not by themselves require POS. |
| `RequirePaymentType` | Consider requiring a payment type so staff explicitly select cash, credit card, or another method. Review the effect on existing workflows. |

### Payment types

Navigate to **Administration > Authorized values > PAYMENT_TYPE**.

Verify these authorized value codes exist:

| Code | Suggested description | Plugin behavior |
| --- | --- | --- |
| `CASH` | Cash | Used to identify eligible cash transactions |
| `CREDITCARD` | Credit card | Used by the Terminal card-payment workflow |

The code, not the human-readable description, determines eligibility. A locally defined code such as `CASH_PAYMENT` does not match the current cash filter. Do not rename an existing payment code or alter historic accountlines without evaluating the reporting impact.

### Cash registers

1. Open **Administration > Cash registers**.
2. Create or select the active register for the appropriate library.
3. Give each register a clear name, such as Main Library Circulation or Main Library POS.
4. Record its numeric register ID. The plugin configuration lists available registers and their library codes.
5. Confirm staff are using the intended library and register when taking payment.

A Koha register is an accounting location within Koha, not a physical Square device. Creating a register does not pair hardware.

For POS, also configure debit types that may be sold and their prices according to the library's normal [Koha point-of-sale setup](https://koha-community.org/manual/latest/en/html/cash_management.html).

### Staff permissions

Staff must have the appropriate Koha accounting/payment permissions (including the permissions to take payments or use POS as applicable). The plugin's staff-facing REST routes require `updatecharges`. Restrict plugin installation and configuration to authorized administrators. Do not grant unrestricted staff access solely to resolve an integration permission error.

## 5. Prepare Square

### Application and credentials

Open the [Square Developer Console](https://developer.squareup.com/apps) using the library's authorized Square account.

1. Create or select the application that will be used by Koha.
2. Select the intended environment.
3. Locate the access token for that environment.
4. Verify that the application/account is authorized to read locations and devices, manage device pairing where needed, and create/read payments and Terminal checkouts.
5. Enter the token in the Koha plugin configuration using the secure staff interface.

If using permission-scoped credentials, consult the Square API reference for each operation. For example, device-code creation requires `DEVICE_CREDENTIAL_MANAGEMENT`, and device listing requires `DEVICES_READ`. Location and payment operations have their own permissions. A valid token with inadequate permissions can still produce authorization failures.

| Environment | API base | Purpose |
| --- | --- | --- |
| Sandbox | `https://connect.squareupsandbox.com` | Simulated checkout and cash records for development/testing |
| Production | `https://connect.squareup.com` | Real merchant account, live card transactions and authorized cash payment records |

Do not mix Sandbox credentials, location IDs, or device IDs with Production. Use the pinned Square API version configured by the plugin rather than changing the version to troubleshoot blindly.

### Square locations

In the Square account, identify the business location representing the library or reporting unit. The name is for human identification; the location ID is what the API and cash configuration require.

A merchant with multiple branches may have multiple Square locations. Confirm reporting requirements with the library before choosing mappings. The current cash feature accepts active USD locations only. Discovering a location does not pair a Terminal.

### Webhook setup

Where webhook notifications are used:

1. Identify the public HTTPS hostname that routes to the Koha API.
2. In the Square Developer Console, open the application and select its matching environment.
3. Create a webhook subscription for Terminal checkout updates (`terminal.checkout.updated`), using an API version compatible with the installed integration.
4. Set the notification URL to the plugin endpoint, for example:

   ```text
   https://staff.example.org/api/v1/contrib/square_terminal/webhook
   ```

5. Copy the subscription's signature key into the corresponding plugin setting.
6. Confirm the URL is identical in both places, including scheme, host, path, and trailing slash (if present).
7. Verify a legitimate test notification is accepted.

Systems may need to configure routing through a reverse proxy, firewall, or WAF. Allow the intended HTTPS webhook path to receive POST requests without an interactive staff login prompt, preserving the request body and Square signature header. Do not open unrelated staff endpoints or disable signature checks to get a webhook working.

The plugin verifies the Square HMAC signature using the configured URL, signature key, and raw request body. A webhook receipt alone does not prove a Koha payment has been posted; the normal browser checkout/finalization workflow must also complete. Cash synchronization uses the Payments API response and is not triggered by a Terminal webhook.

See [Square webhook validation](https://developer.squareup.com/docs/webhooks/step3validate).

## 6. Backend setup and physical Terminal pairing

### Why backend setup is sometimes necessary

A physical Terminal may be signed in to the standard Square point-of-sale application but not paired to the Terminal API application that Koha uses. In that situation, discovering devices in Koha can return no appropriate Terminal even though the equipment is online and the merchant can use it independently.

Pairing changes how the Terminal is used. Coordinate a maintenance window with library staff before signing out of a working device. Confirm that no payment is in progress and that the library understands how the Terminal will be used once paired. Retain another approved payment option if needed. Do not factory reset the device as a first troubleshooting step.

### Step 1: Determine the correct environment and location

Physical Terminal pairing is a Production setup activity. For a non-financial Sandbox test, use a supported Sandbox simulator instead of attempting to pair a live counter device to the test account.

Use Square's API Explorer or an authorized backend session to call:

```http
GET /v2/locations
```

Find the target active location. Record its name, ID and currency.

### Step 2: Check existing devices before creating another code

Call:

```http
GET /v2/devices
```

Compare the returned device names, IDs, status and available location information with the library's actual hardware. This API is paginated; follow any returned cursor if the desired Terminal is not on the first page. If already paired and accessible, reuse its correct device ID rather than re-pairing unnecessarily.

### Step 3: Create a Terminal API pairing code

Use the [Create Device Code API Explorer](https://developer.squareup.com/explorer/square/devices-api/CreateDeviceCode). Select the correct production account/token and API version. Provide the target location ID and a descriptive name identifying the physical register. Use a new unique idempotency key for a new pairing request.

```http
POST /v2/devices/codes
```

Example request body (replace the sample values):

```json
{
  "idempotency_key": "REPLACE_WITH_A_NEW_UUID",
  "device_code": {
    "name": "Main Library Circulation Register 1",
    "location_id": "REPLACE_WITH_SQUARE_LOCATION_ID",
    "product_type": "TERMINAL_API"
  }
}
```

The response includes a device code object. Record:

- `id`: the pairing request identifier.
- `code`: the temporary sign-in code to enter on the Terminal.
- `pair_by`: the expiration deadline.
- `status`: initially normally `UNPAIRED`.

Only share the temporary code with authorized staff through the approved channel. Do not include it in permanent documentation. If it expires before pairing, obtain a fresh code using a fresh idempotency key.

### Step 4: Enter the device code on the Terminal

With staff physically present at the designated device:

1. Ensure the hardware has power and working network access.
2. Finish all existing payment activity.
3. Sign out of the current Square session if required to reach the sign-in screen.
4. Choose the device-code sign-in option and enter the newly generated code.
5. Allow the device to connect and complete pairing.
6. Confirm the Terminal is ready for payment requests from the integrated application.

Exact device menus can vary by firmware. Follow the current [Square Terminal API guide](https://developer.squareup.com/docs/terminal-api/overview) if the screen differs. The connected Terminal should be used as the payment endpoint initiated from Koha, rather than as an independent duplicate cash/card entry system.

### Step 5: Confirm pairing and retrieve the device ID

Retrieve the pairing request using its ID (not the temporary code):

```http
GET /v2/devices/codes/REPLACE_WITH_DEVICE_CODE_ID
```

Wait for pairing status to become `PAIRED` and obtain the associated `device_id`. Recheck the device using the device-list endpoint. Record the full value returned by Square, including a prefix such as `device:` when present, as well as the associated pairing response device ID. The discovery identifier and the identifier accepted by the checkout API must be compared; see the compatibility note below.

The Terminal assignment in Koha uses the device ID, not the device code, pairing request ID, manufacturing serial number alone, or Square location ID.

### Step 6: Map the paired Terminal in Koha

Open the plugin configuration, discover Square devices using the same Production account, and select the verified device for the intended Koha register. Save and confirm the assignment. If discovery is still incomplete, see Section 14; do not insert guessed IDs into the database.

### Device ID compatibility and merchant authorization

A device returned by discovery can have an ID such as `device:EXAMPLE_SERIAL`. This is different from the temporary pairing code and location ID.

During an earlier physical Terminal installation, pairing succeeded and the device appeared in discovery, but checkout still returned a merchant/device authorization error. That installed plugin version passed the discovered identifier directly to the checkout API; the working checkout mapping used the corresponding identifier without the `device:` prefix.

If a paired device is discovered but checkout fails:

1. Verify the merchant and Production environment first.
2. Compare the `device_id` from the paired device-code response with the ID from List Devices.
3. Review how the installed version's `API.pm` resolves the register mapping (the `_device_id_for_register` method).
4. Use the checkout-compatible ID established for that device and plugin version. If necessary, have Systems correct the mapping through an approved configuration change and test the checkout.
5. Do not indiscriminately strip the prefix from all saved device IDs, use unverified serial numbers, or modify cash location assignments to fix a card routing problem.

The preferred solution is a validated mapping or an implementation that handles the identifier format correctly. A previous workaround is not evidence that every Square API version or device requires it.

A typical saved card register mapping is a YAML mapping of register IDs to verified checkout identifiers:

```yaml
---
1: FIRST_VERIFIED_DEVICE_ID
2: SECOND_VERIFIED_DEVICE_ID
```

For example, a library with an upstairs and downstairs circulation desk can route register 1 to the upstairs Terminal and register 2 to the downstairs Terminal. The patron checkout uses the selected register or the register in the staff session; POS passes the selected register. Staff must choose the correct register before sending a payment.

The `RegisterMapping` plugin data key can be inspected read-only (see Section 12). Configure normally through the UI. If the current UI cannot preserve a needed ID format, escalate to Systems/development rather than performing an undocumented database update.

### Optional: backend pairing using a shell

The API Explorer is sufficient for many installations. Systems can also use the following example from an authorized shell with Python 3 and outbound HTTPS. It avoids placing the access token in command arguments, shell history or a file, and prompts explicitly before creating a code. It only performs location/device reads, device-code creation, or device-code retrieval; it does not create payments.

Run only with the approved Square account and coordination described above. The API version should match the integration. Do not run in a recorded/shared terminal session.

```bash
python3 <<'PY'
import getpass
import json
import urllib.error
import urllib.parse
import urllib.request
import uuid

BASE = "https://connect.squareup.com"
VERSION = "2025-01-23"

# Open the controlling terminal because stdin contains this script.
with open("/dev/tty", "r+") as tty:
    def ask(prompt):
        tty.write(prompt)
        tty.flush()
        return tty.readline().strip()

    token = getpass.getpass("Production Square access token: ", stream=tty)
    if not token:
        raise SystemExit("No access token provided.")

    def request(path, body=None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(
            BASE + path,
            data=data,
            headers={
                "Authorization": "Bearer " + token,
                "Square-Version": VERSION,
                "Content-Type": "application/json",
            },
            method="GET" if data is None else "POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            raise SystemExit(
                f"Square returned HTTP {error.code}. "
                "Check the account, permissions and API version."
            ) from None
        except (urllib.error.URLError, TimeoutError):
            raise SystemExit(
                "Request outcome uncertain. Check Square before repeating "
                "a pairing request."
            ) from None

    print("Active locations:")
    locations = request("/v2/locations").get("locations", [])
    active = {x["id"]: x for x in locations if x.get("status") == "ACTIVE"}
    for loc in active.values():
        print(loc["id"], loc.get("name"), loc.get("currency"))

    location = ask("Location ID: ")
    if location not in active:
        raise SystemExit("Choose an active location listed above.")

    print("Existing devices at this location:")
    cursor = None
    while True:
        query = {"location_id": location}
        if cursor:
            query["cursor"] = cursor
        result = request("/v2/devices?" + urllib.parse.urlencode(query))
        for device in result.get("devices", []):
            print(device.get("id"), device.get("attributes", {}).get("name"))
        cursor = result.get("cursor")
        if not cursor:
            break

    action = ask("Action [list/create/check]: ")
    if action == "create":
        name = ask("New device name: ")
        if not name or ask("Type PAIR to create a production pairing code: ") != "PAIR":
            raise SystemExit("No pairing code created.")
        key = str(uuid.uuid4())
        print("Pairing request key:", key)
        result = request("/v2/devices/codes", {
            "idempotency_key": key,
            "device_code": {
                "name": name,
                "location_id": location,
                "product_type": "TERMINAL_API",
            },
        })
    elif action == "check":
        code_id = ask("Device code request ID (not the pairing code): ")
        if not code_id:
            raise SystemExit("No request ID provided.")
        result = request("/v2/devices/codes/" + urllib.parse.quote(code_id, safe=""))
    elif action == "list":
        raise SystemExit(0)
    else:
        raise SystemExit("Unknown action.")

    code = result.get("device_code", {})
    if not code:
        raise SystemExit("Square did not return a device code object.")
    fields = ["id", "name", "location_id", "status", "pair_by", "device_id"]
    if action == "create":
        fields.append("code")
    print(json.dumps({k: code[k] for k in fields if k in code}, indent=2))
PY
```

Keep the returned pairing request ID until the device has been paired. If code creation times out, check the existing codes in Square before creating another one. This is an administrative example, not a plugin command or an automatic provisioning service.

## 7. Configure the plugin

Navigate to **Administration > Plugins > Square Terminal Plugin > Configure**.

### General settings

| Setting | What to enter and why |
| --- | --- |
| Square access token | Token belonging to the selected application/environment. Treat it as a password. Leaving the field blank retains the saved token. |
| Square environment | Sandbox for simulated transactions or Production for live card payments. Changing this also affects cash synchronization configuration. |
| Currency | ISO currency code, normally `USD`. Cash synchronization supports USD only. The current payment implementation uses integer cents; verify supported currency handling before using card payments in another currency. |
| Square API version | The version sent with requests, default `2025-01-23`. Keep the tested version unless a change has been reviewed. |
| Webhook URL | Exact public HTTPS URL in the Square subscription; must match for signature verification. |
| Webhook signature key | Secret for that subscription. Leave blank to keep the stored key. |

Discovery may use values currently entered in the form. Discovery is not the same as saving settings. Confirm the submitted values and save once the mappings have been reviewed.

### Available Koha cash registers

The register table is generated from Koha. It identifies each register by its ID, name and owning library. Use it to select the right register, particularly at libraries with similar register names. Manage register creation and archival in Koha Administration, not in Square.

### Square device discovery and Terminal assignments

Click **Discover Square devices and locations**. The device discovery table displays available device names, models and IDs. In Sandbox, the simulator option may also be present.

Under **Square Terminal assignments**:

1. Select a Koha cash register.
2. Select the verified Square device from the list.
3. Use **Add another register / device** (or the equivalent Add another control) for additional mappings.
4. Review each pairing and save.

Each register has one default card Terminal assignment. Verify physical devices before assigning them, especially when Square returns duplicate display names. An unmapped register cannot initiate the plugin's card checkout. Do not send two simultaneous checkouts to the same physical Terminal.

### Cash synchronization settings

| Setting | Purpose |
| --- | --- |
| Enable cash payment synchronization | Opt in to recording new eligible Koha cash payments in Square. Default is off. This does not independently schedule a worker. |
| Pause cash payment submissions to Square | Keep collecting and, when authorized, queueing payments while suppressing submission. Save to apply. Existing boundaries and mappings remain intact when only the pause changes. |
| Authorize production cash payment synchronization | Explicit administrator approval for production cash queueing and submission. Disabled by default. The worker also requires `--allow-production`. Does not affect card payments. |
| Square location discovery | Shows active locations associated with the current Square account, including location ID and currency. |
| Square location assignments | Map each participating Koha register to its Square reporting location. A blank assignment excludes that register. Multiple registers may share a location. |
| Saved activation boundary | Last excluded Koha accountline ID for that register's saved cash configuration. Only newer qualifying payments are candidates. |

Cash location assignments are independent of card Terminal assignments. Cash-only registers need not be assigned a physical Square Terminal.

### Emergency cash submission controls

The emergency control is separate from the main configuration form.

- **Stop Square cash submissions** sets an independent stop flag without changing the register assignments, saved credentials, regular pause, or queued records.
- **Clear emergency stop** removes only the emergency flag. It does not enable synchronization, clear the regular pause, or automatically transmit payments.
- Requests already starting or in progress may still finish. The worker checks the flag before processing and between submissions; it cannot revoke a completed or in-flight Square API request.
- Queue population may continue while submissions are stopped.
- This is a cash submission control, not an emergency stop for the existing card Terminal workflow.

The separate POST form uses Koha CSRF protection. Use the authenticated staff configuration page, not direct database updates, for normal stop/resume operations.

## 8. Collect card payments

### Patron account payments

1. Open the patron in the Koha staff interface and navigate to Accounting / Make payment.
2. Select the charge(s) to pay, or choose the individual payment action.
3. Select or confirm the correct cash register.
4. Click **Pay via Square**.
5. Confirm the amount in the prompt. For a partial payment, use a valid amount no greater than the outstanding selected balance.
6. Have the patron complete the checkout on the designated Terminal.
7. Wait for Koha to report the result. Confirm that the payment was applied to the account and provide the receipt according to library policy.

The browser creates a checkout, polls its status, and calls the patron finalization endpoint when the checkout is complete. The server checks the payment and current outstanding charges before posting the credit. The Square payment ID is used in Koha's payment note to protect against repeat finalization.

Do not also submit a normal Koha payment for the same card charge. Do not close or reload the browser while finalization is in progress.

### Point of sale card purchases

1. Open Koha POS and add the products or services to the sale.
2. Confirm quantities and total, and select the correct register.
3. Click **Pay via Square** and confirm the total.
4. Allow the customer to complete checkout on the Terminal.
5. Wait for the completed payment to be validated and the native Koha POS form to submit.
6. Confirm the sale and receipt in Koha.

The plugin sets the payment type to `CREDITCARD` and preserves the ordinary Koha POS transaction workflow. It checks the returned checkout amount against the expected total and guards against repeat submission in the active browser session. It is not a separate persistent POS card reconciliation queue.

### Cancelled, failed or timed-out card checkouts

The payment modal allows staff to request dismissal. Browser polling is bounded (approximately one minute in the current implementation). A browser timeout, a canceled modal, or a lost connection is not sufficient proof that no payment was taken.

Before attempting a new payment, check the Terminal and the Square checkout/payment record. If Square shows a completed card payment but Koha has no corresponding entry, stop and escalate to authorized staff. Do not charge the card again. Reconcile the existing payment and Koha record first.

## 9. Cash payment synchronization

### What is synchronized?

The worker observes committed Koha financial records and builds a local queue. It records those payments in Square using the Payments API with `source_id: CASH`, without charging a card or sending anything to a physical Terminal.

A payment is eligible when all relevant conditions are satisfied:

- Cash synchronization is enabled.
- Its accountline belongs to an active, mapped register.
- Its `accountlines_id` is greater than that register's saved activation boundary.
- Its `payment_type` is exactly `CASH`.
- Its `credit_type_code` is `PAYMENT` (patron payment) or `PURCHASE` (POS purchase).
- It originates from the staff interface (`interface = 'intranet'`).
- It is a valid negative Koha payment amount, convertible to positive USD cents.
- It is not voided and has no existing cash ledger entry.

Card payments, debits, writeoffs, refunds, online/other-interface payments, and transactions at unmapped or archived registers are not automatically synchronized.

### Activation boundaries and configuration changes

On initial activation, the plugin records the current maximum accountline ID as the boundary for each mapped register. Existing payments at or below that value are deliberately excluded. For example, a boundary of 1146 permits qualifying accountline 1148 but excludes 1146.

| Change | Boundary behavior |
| --- | --- |
| Save unchanged configuration | Existing boundaries retained |
| Change only pause or production authorization | Existing boundaries retained |
| Add a new register | Establish a boundary for the new register |
| Change a register's Square location | Establish a new boundary for the affected register |
| Remove a register | Remove its active boundary |
| Disable synchronization | Clear active boundaries |
| Re-enable synchronization | Establish new boundaries |
| Change token, environment, currency or API version | New configuration fingerprint; affected boundaries are re-established |

The plugin prevents relevant configuration changes if outstanding queued or eligible unqueued payments would be abandoned. It uses shared database locking and a transaction during configuration saves. This does not lock ordinary Koha payment activity or guarantee that accountline ID assignment and commit order are identical.

**Before enabling/disabling synchronization or changing credentials, environment, currency, API version, or location assignments, stop payment activity at all affected registers.** Let in-progress transactions finish, reconcile outstanding work, and keep those registers inactive until the save succeeds. This precaution is not needed for a change limited to regular pause/resume.

Do not edit activation boundaries in SQL to force historical synchronization. If older payments must be reconciled, coordinate a separate reviewed accounting process.

### Initial Sandbox activation

1. Verify the plugin is enabled, the selected environment is Sandbox, and Currency is USD.
2. Stop payment activity temporarily at the test register.
3. Discover Square locations and select an active test location for that register.
4. Select **Enable cash payment synchronization** and **Pause cash payment submissions to Square**.
5. Save and verify the saved boundary and location mapping.
6. Resume ordinary test register activity.
7. Run the worker in dry-run mode. There should be no historical candidates if no new payments were taken.
8. Enter fresh test cash payments in Koha using the workflow below.
9. Preview and queue the new payments while paused.
10. Review the ledger before unpausing and submitting a small batch.

### Initial Production activation

Production cash synchronization records actual cash transactions in the library's Square merchant account. It does not initiate card charges, open a physical cash drawer, or collect money on behalf of staff.

Production operation requires all of the following:

- The plugin is enabled.
- The selected Square environment is Production.
- Cash synchronization is enabled.
- An appropriate active Square location is assigned to each participating register.
- Currency is USD.
- The administrator has saved **Authorize production cash payment synchronization**.
- The command-line worker is invoked with `--allow-production`.
- Payment submission is not paused or emergency-stopped.

The existing Square Terminal card payment workflow is not affected by cash synchronization authorization.

#### Controlled initial rollout

1. Coordinate the activation with Systems, library management, and the staff responsible for financial reconciliation.
2. Install the matching plugin release and verify that the packaged worker is available.
3. Leave any scheduled cash synchronization job stopped.
4. Verify the production merchant account, credentials, currency, and intended Square location. Use location discovery before assigning registers.
5. Select one register for the initial pilot. Stop payment activity at affected registers before establishing or changing activation boundaries.
6. Enable cash payment synchronization and select **Pause cash payment submissions to Square**. Initially leave production authorization unchecked.
7. Save and review the assigned location and activation boundary.
8. Run a read-only dry-run using the correct Koha service account and environment.
9. Review all eligible candidates and outstanding ledger entries. Older installations may already have activation boundaries or queued payments. Authorizing production does not automatically reset those boundaries.
10. Once the configuration and outstanding payments have been reviewed, explicitly authorize production cash synchronization and save. Keep submissions paused.
11. Record a new authorized cash transaction in Koha using the ordinary Cash payment workflow.
12. Preview and queue the payment using the production-authorized worker. Verify its amount, register, location, and pending status.
13. When the intended pilot payment is the only eligible pending submission, unpause cash submissions and process a single payment using `--sync --allow-production --limit 1`.
14. Verify the completed cash payment in both the Koha reconciliation ledger and Square. Compare the amount, currency, location, reference, and Square payment ID.
15. Repeat the controlled test for the other cash payment workflow, such as a POS purchase.
16. Confirm that repeated synchronization does not create duplicate transactions.
17. Only after successful live reconciliation should Systems enable the recurring production worker.

Do not record the same cash payment separately in Square. If an unexpected payment, discrepancy, or uncertain submission occurs, stop submissions and reconcile the existing records before resuming.

Production authorization does not automatically schedule the worker. Unchecking the authorization prevents further production queueing and submission without deleting existing ledger records.

### Staff workflow for cash patron payments

1. Open the patron account and select the charge(s).
2. Collect the cash and provide change using the normal library procedure.
3. Select the ordinary Koha cash payment method (`CASH`) and mapped register.
4. Complete the standard Koha payment form.
5. Verify the patron balance and provide a receipt.

Do not click **Pay via Square** and do not record the same cash separately on a Square Terminal. The worker will record the qualifying Koha payment in Square later.

### Staff workflow for cash POS purchases

1. Open Koha POS and select the products and register.
2. Collect the money, enter the tendered amount and give change as appropriate.
3. Select Cash and confirm the standard POS sale.
4. Provide the receipt.

A cash POS purchase is synchronized as one payment for the net purchase amount, not as separate Square catalog items. The worker uses Koha's recorded payment amount for both the amount and buyer-supplied amount in Square. If a customer gave $10 for an $8 purchase and received $2 change, the payment record contains $8; Square's calculated change is zero because the actual tender/change details are not copied.

### How the ledger and worker cooperate

```mermaid
flowchart TD
    A["Cash payment recorded in Koha"] --> B{"Eligible accountline?"}
    B -->|No| C["Excluded"]
    B -->|Yes| D["Persist pending ledger entry"]
    D --> E{"Submission allowed?"}
    E -->|No| F["Preserve pending entry"]
    E -->|Yes| G["Revalidate original payment"]
    G --> H{"Valid?"}
    H -->|No| I["Cancelled or needs review"]
    H -->|Yes| J["Persist submitting and attempt"]
    J --> K["Send cash payment to Square"]
    K --> L{"Response verified?"}
    L -->|Yes| M["Synced"]
    L -->|No| N["Needs review"]
```

The persisted payload contains a unique idempotency key, the Square location, positive amount in cents, currency, cash details, reference such as `koha-1148`, and an audit note identifying the kind of payment, accountline and register. No patron name or card details are needed.

Before calling Square, the worker checks the original accountline, register and saved configuration, and confirms the stored request still matches. It commits the submitting status and increments attempts before making the remote request. Verified completed cash payments become synced; mismatches or uncertain results require review. The worker does not automatically replay uncertain transactions.

## 10. Command-line synchronization worker

### Deployment and execution context

The synchronization worker is packaged with the plugin at:

    Koha/Plugin/Com/ByWaterSolutions/SquareTerminal/cash-sync.pl

The original `scripts/cash-sync.pl` remains available in the development repository as a compatibility launcher. Production installations should use the worker packaged with the installed plugin rather than an unrelated source checkout.

Both entry points require the correct Koha Perl environment and instance database context. The worker rejects execution through CGI.

#### Identify the installed worker

For a package-based Koha installation, begin by entering the correct instance's service environment:

    sudo koha-shell INSTANCE

Replace `INSTANCE` with the actual Koha instance name.

Verify the execution identity and environment:

    whoami
    echo "$KOHA_CONF"
    echo "$PERL5LIB"

Determine the configured plugin directories:

    perl -MC4::Context -e '
        my $dirs = C4::Context->config("pluginsdir");
        print "$_\n" for ref($dirs) eq "ARRAY" ? @$dirs : $dirs;
    '

Multiple plugin directories may be returned. Identify the directory containing the installed Square Terminal plugin.

For example, after replacing the placeholder with the actual installed plugin root:

    PLUGIN_ROOT=/path/to/verified/plugins
    WORKER="$PLUGIN_ROOT/Koha/Plugin/Com/ByWaterSolutions/SquareTerminal/cash-sync.pl"

    test -f "$WORKER"
    perl "$WORKER" --help
    perl "$WORKER" --dry-run

These commands display worker information and preview eligible payments without recording new Square payments.

Systems must verify the correct instance, service account, plugin version, ownership, permissions and Perl module paths. The worker must not be run as root or with another library's database configuration.

#### Verify the release package

The KPZ should contain the packaged worker. Confirm this before deployment:

    unzip -l /path/to/plugin.kpz | grep 'SquareTerminal/cash-sync.pl'

If the worker is missing, stop the deployment and obtain the correct release package.

#### Development environment

From a KTD shell with a development checkout:

    cd ~/koha-plugin-square-terminal
    perl -I. -I/kohadevbox/koha scripts/cash-sync.pl --help
    perl -I. -I/kohadevbox/koha scripts/cash-sync.pl --dry-run

### Operating modes

Only one mode may be selected. Omitting a mode defaults to read-only preview.

| Option | Effect |
| --- | --- |
| `--dry-run` | Lists eligible candidates; no queue inserts or Square payment requests |
| `--queue-only` | Persists eligible candidates in the ledger; does not submit payments to Square |
| `--sync` | Queues eligible payments and processes eligible pending ledger entries |
| `--allow-production` | Explicitly authorizes production queueing and submission for this execution when saved administrator authorization is also present |
| `--limit N` | Batch limit from 1 through 100; default 10 |
| `--help` | Displays command usage |

In sync mode, the batch limit applies independently to queue population and processing. A run can therefore discover new payments and process previously queued payments. A dry-run only previews candidates, not all pending or unresolved ledger entries.

Production dry-run does not require the authorization checkbox or command-line flag. Production queue-only and synchronization modes require both authorizations. Missing authorization results in an execution failure without creating new production ledger entries or submitting payments.

#### Authorized production examples

After the configuration, ledger and activation boundaries have been reviewed:

    perl "$WORKER" --dry-run
    perl "$WORKER" --queue-only --allow-production --limit 1

After completing the pilot approval and clearing the regular pause:

    perl "$WORKER" --sync --allow-production --limit 1

Queue-only persists records locally; it does not send a payment request to Square. Synchronization submits eligible pending payments and may create live Square cash records.

Examples for KTD:

```bash
# Read-only preview
perl -I. -I/kohadevbox/koha scripts/cash-sync.pl --dry-run

# Persist candidates locally without Square submissions
perl -I. -I/kohadevbox/koha scripts/cash-sync.pl --queue-only --limit 10

# Submit at most one pending payment after reviewing the Sandbox queue
perl -I. -I/kohadevbox/koha scripts/cash-sync.pl --sync --limit 1
echo "Exit code: $?"
```

### Reading the worker output

The worker returns structured JSON. Example for a successful Sandbox run:

```json
{
  "mode": "sync",
  "queue": {
    "acquired": 1,
    "enabled": 1,
    "queued": 0,
    "payments": []
  },
  "submission": {
    "acquired": 1,
    "enabled": 1,
    "emergency_stopped": 0,
    "processed": 1,
    "payments": [
      {
        "accountlines_id": 1148,
        "id": 241,
        "status": "synced",
        "square_payment_id": "EXAMPLE_PAYMENT_ID",
        "error": null
      }
    ]
  }
}
```

- `acquired`: whether the worker obtained the synchronization lock.
- `enabled`: saved synchronization state when evaluated.
- `queued`: number of newly persisted records.
- `processed`: number of pending records examined/processed, not necessarily successfully synchronized.
- `paused` or `emergency_stopped`: submission was suppressed or stopped.
- `payments`: results for the work performed in the run.

| Exit code | Meaning |
| --- | --- |
| 0 | Normal completion, including no work, disabled, paused or lock-busy cases as applicable |
| 1 | Execution or configuration failure |
| 2 | Invalid CLI options or arguments |
| 3 | A newly processed payment requires manual review |

Check the returned JSON and persistent ledger as well as the exit code. A later run can return zero even when an unresolved payment remains in the ledger. Exit code zero alone is not proof that all payments are synchronized.

### Scheduling (Systems only)

The plugin does not automatically install a recurring worker. A one-time invocation processes the requested batch and exits.

A scheduled job must be configured by Systems after the initial controlled test and reconciliation have succeeded.

#### Scheduling prerequisites

- Verify the installed KPZ and worker version.
- Verify the correct Koha service account, `KOHA_CONF`, `PERL5LIB` and absolute worker path.
- Ensure the worker and log directory have appropriate ownership and permissions.
- Confirm production authorization, pause and emergency stop settings.
- Confirm each participating register's location and activation boundary.
- Assign responsibility for monitoring failures and financial reconciliation.
- Confirm no duplicate cash synchronization job is already configured.

Use the organization's approved instance-specific cron or timer mechanism.

#### Example service-account crontab

The following is an example, not a ready-to-install configuration. Replace all placeholder paths and instance names with values verified on the actual server.

    KOHA_CONF=/etc/koha/sites/INSTANCE/koha-conf.xml
    PERL5LIB=/verified/koha/perl/library/path

    # Run every five minutes after successful production pilot approval.
    */5 * * * * /usr/bin/perl /verified/plugins/Koha/Plugin/Com/ByWaterSolutions/SquareTerminal/cash-sync.pl --sync --allow-production --limit 10 >> /verified/protected/logs/cash-sync.log 2>&1

If using a service-account crontab, an authorized Systems administrator can edit the verified account's crontab using:

    sudo crontab -u SERVICE_ACCOUNT -e

Do not install the example under root's crontab or confuse the instance name with its service account. For Sandbox scheduling, omit `--allow-production` and use only the dedicated test instance's verified configuration.

The noninteractive job must receive the same instance and Perl environment as the validated manual execution. Shell startup files are not necessarily loaded by cron. The log directory must be writable by the service account and inaccessible to unauthorized users.

#### Monitoring and recovery

Review worker exit codes, JSON results, synchronization history, unresolved payments and queue age. Configure log rotation and alerts for worker failures.

The database advisory lock prevents concurrent cooperating workers. Avoid redundant or overlapping schedules.

Do not configure automatic replay of interrupted or uncertain Square submissions. Investigate existing Square records before taking corrective action.

For planned upgrades, stop the scheduled worker and pause submissions. Validate the new release before restarting the schedule.

For unexpected discrepancies, use the emergency stop and disable the scheduled worker as necessary. Requests already beginning or in progress may still complete.

## 11. Reconciliation and recovery

### Cash payment reconciliation interface

The bottom of the plugin configuration page includes a read-only synchronization summary and recent synchronization history. The summary aggregates payment count and amount by status, currency and environment. The history displays up to 100 recent ledger entries, including identifiers, status, attempts, and available reconciliation warnings. The status dropdown filters the loaded history; it is not a complete historical search of all accountlines.

The interface reflects the local ledger and selected current Koha data. It does not query Square to verify whether a payment has subsequently changed. It also does not display every eligible payment that has not yet been queued. Use dry-run and backend checks in addition to this screen.

### Ledger statuses

| Status | Meaning | Action |
| --- | --- | --- |
| `pending` | Prepared locally; eligible for a first submission if controls and validations allow | Allow normal worker processing or inspect when delayed |
| `submitting` | Attempt persisted; request may be in progress or interrupted | Verify no worker is still active, then reconcile with Square |
| `synced` | Square response passed the plugin's completion, amount, currency, location and cash type checks | Normally no action; retain for audit |
| `needs_review` | Validation failed, response mismatched, or submission outcome is uncertain | Investigate before taking any further accounting action |
| `cancelled` | Original Koha cash payment was voided before a valid submission attempt | Confirm cancellation is appropriate; no automatic Square request |

A previously attempted pending row or one with any non-null Square payment ID is inconsistent, even if the ID is an empty string. The reconciliation history flags these conditions. Previously attempted rows are not automatically submitted again.

### Verify an existing Square payment

When the ledger stores a Square payment ID, use the [Get Payment API](https://developer.squareup.com/reference/square/payments-api/get-payment) or the appropriate Square account's transaction view. The API request is:

```http
GET /v2/payments/REPLACE_WITH_SQUARE_PAYMENT_ID
```

Compare the payment ID, reference, source type, currency, amount, location, status, and relevant timestamps with the Koha accountline and ledger. A valid cash record should have `source_type: CASH`, the expected amount/currency/location, and `status: COMPLETED`.

If no Square payment ID is available, search the correct Square account and location by transaction time and amount, then compare the Koha reference/note where available. If a match cannot be established, escalate. Absence from an initial search is not proof that the request failed.

### Resolve an uncertain or interrupted payment

1. Stop further cash submissions if the problem appears systemic.
2. Record the ledger ID, accountline ID, amount, environment, location, attempt count, error, and any known Square payment ID.
3. Verify the original Koha financial record and the Square transaction independently.
4. Determine with Systems and authorized finance staff whether Square actually recorded the payment and whether the two systems agree.
5. Follow the approved reconciliation procedure. Preserve the original ledger and all audit evidence.

Do not delete a ledger row, set its status back to pending, reset attempts, generate a replacement key, or create another Square payment simply to make an error disappear. These actions can undermine duplicate prevention and create accounting discrepancies. Do not edit a Koha financial record or issue a Square refund solely to fix a synchronization warning.

### Voids, refunds and changes after synchronization

If an eligible Koha payment is voided before submission, the worker can cancel the unattempted ledger entry. Once Square has accepted a payment, Koha voids or changes do not automatically reverse it in Square. Conversely, Square refunds or adjustments do not automatically update Koha. Reconcile these operations separately using library policy and an authorized workflow. Cash refunds and reversal synchronization are outside the current implementation.

## 12. Backend diagnostics

The following examples are read-only unless explicitly noted. Run them only for the intended database, with appropriate permissions. Do not paste secrets or patron information into public support channels.

For a package-based instance:

```bash
sudo koha-mysql INSTANCE
```

For KTD, the instance is normally `kohadev`:

```bash
sudo koha-mysql kohadev
```

First confirm the database:

```sql
SELECT DATABASE();
```

### Inspect saved settings without exposing credentials

```sql
SELECT plugin_key,
       CASE
         WHEN plugin_key = 'SquareAccessToken'
         THEN IF(COALESCE(LENGTH(plugin_value), 0) > 0,
                 '[CONFIGURED]', '[NOT CONFIGURED]')
         ELSE plugin_value
       END AS setting
FROM plugin_data
WHERE plugin_class = 'Koha::Plugin::Com::ByWaterSolutions::SquareTerminal'
  AND plugin_key IN ('__ENABLED__', 'SquareAccessToken', 'SquareEnvironment',
                     'SquareVersion', 'Currency', 'EnableCashSync',
                     'PauseCashSync', 'EmergencyCashStop',
                     'RegisterMapping', 'CashLocationMapping', 'CashRegisterBoundaries')
ORDER BY plugin_key;
```

An absent or false `EnableCashSync` setting means cash synchronization is not enabled. A missing mapping/boundary indicates no active assignment. Never use an unfiltered dump of plugin_data when sharing diagnostics.

### Verify the saved Square account from a backend shell

If discovery fails, Systems can distinguish an account/credential problem from a physical device pairing problem by reading locations and devices using the plugin's actual saved settings. Run in the correct Koha instance shell and matching checkout. This KTD example deliberately prints only the relevant identifiers and names, never the token.

```bash
perl -I. -I/kohadevbox/koha \
  -MKoha::Plugin::Com::ByWaterSolutions::SquareTerminal \
  -MKoha::Plugin::Com::ByWaterSolutions::SquareTerminal::API -e '
    my $plugin = Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});
    my $env = $plugin->retrieve_data("SquareEnvironment") // "";
    die "Invalid environment\n" unless $env =~ /^(sandbox|production)$/;
    my $token = $plugin->retrieve_data("SquareAccessToken");
    die "No token configured\n" unless $token;
    my $version = $plugin->retrieve_data("SquareVersion") || "2025-01-23";
    print "Environment: $env; API version: $version\n";
    for my $resource (qw(locations devices)) {
        my $response =
            Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request(
                token => $token, environment => $env,
                square_version => $version, method => "GET",
                path => "/v2/$resource",
            );
        die "Unable to retrieve $resource\n" unless $response->{ok};
        my $json = $response->{json};
        print "$resource:\n";
        for my $row (@{ $json->{$resource} || [] }) {
            my $name = $row->{name} // $row->{attributes}->{name} // "";
            print join(" | ", $row->{id} // "", $name), "\n";
        }
        print "More pages available; use the API Explorer to follow the cursor.\n"
            if $json->{cursor};
    }
  '
```

If locations can be retrieved but there are no appropriate Production devices, check the pairing workflow in Section 6. If both calls fail, verify credentials, environment, access permissions, API version and network connectivity. This diagnostic does not create a device code or a payment.

### Check Koha cash registers and newer transactions

```sql
SELECT id, name, branch, archived
FROM cash_registers
ORDER BY id;
```

Replace the example boundary with the saved value for the register being investigated.

```sql
SELECT accountlines_id, credit_type_code, payment_type, amount,
       register_id, branchcode, interface, status, date
FROM accountlines
WHERE register_id = 1
  AND accountlines_id > 1146
ORDER BY accountlines_id;
```

A cash credit is stored as a negative Koha amount. An eligible $5 payment ordinarily appears as -5.000000; the Square amount is 500 cents. Debit lines and purchase charges with positive amounts are not separate cash payments.

### Verify the ledger schema and entries

```sql
SHOW COLUMNS
FROM koha_plugin_com_bywatersolutions_squareterminal_cash_payments;

SELECT id, accountlines_id, register_id, location_id, environment,
       amount_cents, currency, status, attempts, square_payment_id,
       last_error, created_on, synced_on
FROM koha_plugin_com_bywatersolutions_squareterminal_cash_payments
ORDER BY id DESC
LIMIT 100;
```

Avoid including the raw request payload, idempotency key or configuration fingerprint in routine support output. They are internal audit values.

### Summary totals

```sql
SELECT environment, currency, status,
       COUNT(*) AS payment_count,
       SUM(amount_cents) / 100 AS total,
       SUM(attempts) AS total_attempts,
       COUNT(DISTINCT square_payment_id) AS unique_square_payments
FROM koha_plugin_com_bywatersolutions_squareterminal_cash_payments
GROUP BY environment, currency, status
ORDER BY environment, currency, status;
```

Group Sandbox and Production separately, and do not combine different currencies. These totals cover the ledger, not all Koha payment activity or Square deposits.

### Identify inconsistent or unresolved rows

```sql
SELECT id, accountlines_id, environment, status, attempts,
       square_payment_id, last_error, updated_on
FROM koha_plugin_com_bywatersolutions_squareterminal_cash_payments
WHERE status IN ('submitting', 'needs_review')
   OR (status = 'pending'
       AND (attempts > 0 OR square_payment_id IS NOT NULL))
   OR (status = 'synced'
       AND (square_payment_id IS NULL OR square_payment_id = ''))
ORDER BY updated_on;
```

Use this query for review, never as the basis for an indiscriminate update/delete.

### Retrieve an existing Square payment from a Koha-aware shell

This development example uses the plugin's stored configuration and private API helper. It is a read-only GET and intentionally requires Sandbox. Replace the example payment ID with a known ID from the ledger. Use the verified plugin module paths for the environment.

```bash
perl -I. -I/kohadevbox/koha \
  -MKoha::Plugin::Com::ByWaterSolutions::SquareTerminal \
  -MKoha::Plugin::Com::ByWaterSolutions::SquareTerminal::API \
  -MJSON::PP -e '
    my $id = shift @ARGV;
    die "Invalid payment ID\n" unless $id && $id =~ /^[A-Za-z0-9_-]+$/;
    my $plugin = Koha::Plugin::Com::ByWaterSolutions::SquareTerminal->new({});
    my $environment = $plugin->retrieve_data("SquareEnvironment") // "";
    die "Sandbox required\n" unless $environment eq "sandbox";
    my $result =
        Koha::Plugin::Com::ByWaterSolutions::SquareTerminal::API::_square_request(
            token          => $plugin->retrieve_data("SquareAccessToken"),
            square_version => $plugin->retrieve_data("SquareVersion"),
            environment    => $environment,
            method         => "GET",
            path           => "/v2/payments/$id",
        );
    die "Retrieval failed\n" unless $result->{ok};
    my $p = $result->{json}->{payment};
    die "Missing payment\n" unless ref($p) eq "HASH";
    print JSON::PP->new->canonical->pretty->encode({
        map { $_ => $p->{$_} }
            qw(id amount_money location_id reference_id source_type status)
    });
  ' EXAMPLE_PAYMENT_ID
```

This does not expose the token in the command line. The currency is contained in the `amount_money` object. The private helper can change in later releases; for Production reconciliation use the approved Square administrative workflow.

## 13. Sandbox acceptance testing

### Card checkout

Use a Square Sandbox token and a supported simulator. The configuration may offer a **Sandbox Simulator — Successful Payment** entry. Do not assign a simulator UUID to a live register.

| Test | Expected result |
| --- | --- |
| Single patron charge | Completed checkout and one correct Koha payment |
| Multiple selected charges | Correct total and payment allocations |
| Partial payment | Remaining balance correct |
| POS sale | Correct total; standard POS transaction and CREDITCARD type |
| Cancel/failed checkout | No unintended Koha payment; verify external result |
| Network timeout | Staff warned to reconcile before another charge |
| Missing or wrong mapping | Checkout refused |
| Amount/currency mismatch | Payment not finalized automatically |
| Outstanding balances change | Current balances revalidated |
| Repeated patron finalization | Existing payment not applied again |

### Cash synchronization

Use a disposable Sandbox Koha database and dedicated test register.

1. Enable cash synchronization while paused and save the active test-location mapping.
2. Verify the saved activation boundary and run a preview.
3. Record a $5 patron payment using normal Koha Cash.
4. Record a $3 POS purchase using normal Koha Cash.
5. Preview and confirm that only the two new credit lines are eligible.
6. Run queue-only; expect two pending rows, 500 and 300 cents, distinct idempotency keys, and zero attempts.
7. Run queue-only again; expect zero additional rows.
8. With pause active, run sync; confirm no Square submissions and unchanged queued records.
9. Exercise emergency stop and confirm it prevents submissions without clearing pause, mapping or boundary. Clear it afterward.
10. Save with regular pause cleared and run sync with limit 1.
11. Check the first row is synced with one attempt and a Square payment ID. Retrieve it from Square.
12. Run sync again with limit 1; inspect the second record.
13. Repeat sync; expect zero newly queued or processed records.
14. Confirm both Square payments independently: completed, cash, USD, expected location, correct references, distinct IDs, total 800 cents.
15. Verify the original Koha payments, register reporting, and reconciliation screens have not been altered beyond the expected ordinary payment activity.

The development implementation was exercised using this scenario: both cash types were recorded successfully in Square Sandbox for a total of $8.00, with one attempt per record and distinct Square payment IDs. Repeated worker runs did not create duplicates. This verifies the live Sandbox API path. Production authorization and submission behavior are additionally covered by mocked integration tests; a controlled live merchant-account pilot is still required.

Additional failure cases should be tested using mocks or an isolated fixture database, not by corrupting actual payment records or intentionally submitting duplicate payments.

## 14. Troubleshooting

| Symptom | Checks and response |
| --- | --- |
| No Square button | Verify plugin enabled, staff permissions, correct Koha staff page, JavaScript loading and relevant register/payment configuration. Inspect browser console and network requests. |
| Missing checkout ID | Check API response, credentials, environment and version. Verify server connectivity and Koha logs. |
| No Square device mapped for this register | Check the selected register ID and the saved card device assignment. Discover and verify the device before remapping. |
| No devices in discovery | Confirm token/environment, Square merchant, device-list permissions, paging, and whether the hardware was paired through the Terminal API. A normal Square login is not sufficient evidence of API pairing. |
| Device appears but no prompt arrives | Confirm device is online, in connected mode, paired to the expected merchant/location, available, and not processing another checkout. |
| Device code expired or rejected | Check status and expiration. Coordinate a fresh code if necessary; do not guess or manually edit the device ID. |
| No Square locations or inactive location | Confirm the correct account/environment and location access. Cash synchronization requires an active USD location. |
| HTTP 401/403 from Square | Check token and authorization scopes. Do not expose the token in logs or relax Koha staff security. |
| HTTP 403 from Koha | Check authenticated session and staff permissions, and distinguish webhook signature errors from staff route authorization. |
| Checkout completes but Koha does not update | Do not charge again. Verify Square checkout/payment ID, amount, currency, current balance, browser errors and Koha finalization logs. |
| Webhook authentication fails | Check exact URL, subscription key, signature header, preserved raw body and reverse proxy routing. |
| Cash payment missing from preview | Check CASH code, credit type, amount, intranet interface, register mapping, archive/void state, boundary, and existing ledger entry. |
| Queue grows but nothing is submitted | Check regular pause, emergency stop, enabled state, worker schedule, lock results, environment and valid pending entries. |
| Fingerprint mismatch | Saved settings no longer match verified credentials/environment/currency/version. Stop submissions, reconcile affected work and save through the supported UI. |
| Configuration save blocked | Outstanding queued or unqueued payments may be affected, or the synchronization lock is held. Resolve outstanding work and retry when safe. |
| Production cash submission refused | Verify saved production authorization, the `--allow-production` option, configuration fingerprint, credentials, pause and emergency stop state. Do not bypass the safeguards. |
| Pending row has prior attempt or Square ID | Treat as inconsistent; do not reset attempts or resubmit. Reconcile. |
| Submitting/needs_review remains | Verify current worker state and the Square record. There is no automatic retry for uncertain outcomes. |
| Reconciliation summary differs from Square | Check scope, date, environment, location, currency and unqueued payments; verify any subsequent refunds or changes independently. |
| Worker cannot locate Koha modules | Use the correct Koha service environment, verify include paths, installed plugin version and script deployment. |
| Ledger table missing | Check plugin installation/upgrade and server logs. Invoke the supported plugin initialization procedure; do not drop or manually recreate a populated table. |

### Collecting useful support information

Provide the Koha version, plugin release/commit, environment, affected branch and register, approximate transaction time, amount, accountline ID, Square checkout or payment ID if known, and relevant redacted error messages. For cash include status, attempts, activation boundary and whether the worker is paused or stopped. Do not provide full access tokens, webhook signature keys, pairing codes, card details or unnecessary patron data.

## 15. Technical reference

### Main files

| Path | Responsibility |
| --- | --- |
| `Koha/Plugin/Com/ByWaterSolutions/SquareTerminal.pm` | Plugin metadata/lifecycle, configuration, discovery, register mapping, configuration safeguards, locks, table creation, emergency controls and reconciliation display data |
| `SquareTerminal/API.pm` (under the same plugin directory) | REST handlers, Square request helper, Terminal checkout creation/status/dismissal, patron finalization, webhook verification |
| `SquareTerminal/CashPayments.pm` | Eligibility, amount conversion, payload preparation, durable queue, submission validation, status transitions and reconciliation methods |
| `SquareTerminal/configure.tt` | Staff configuration form, device/location assignment, safety controls and ledger history |
| `SquareTerminal/intranet.js` | Staff payment buttons, checkout modal/polling, cancellation and POS integration |
| `SquareTerminal/openapi.json` | Plugin REST route definitions and authorization |
| `SquareTerminal/PLUGIN.yml` | Plugin release metadata |
| `Koha/Plugin/Com/ByWaterSolutions/SquareTerminal/cash-sync.pl` | Packaged command-line cash synchronization worker |
| `scripts/cash-sync.pl` | Development compatibility launcher for the packaged worker |
| `scripts/cash-sync-preview.pl` | Development preview helper; not a TAP test |
| `scripts/test-cash-*.pl` | Development cash test suites |
| `t/00-load.t` | Existing plugin load test |
| `gulpfile.js`, `package.json`, `.github/workflows/main.yml` | Build and release tooling |

### Plugin API routes

The base is `/api/v1/contrib/square_terminal`.

| Method | Relative path | Purpose |
| --- | --- | --- |
| POST | `/checkout/{accountlines}` | Create patron Terminal checkout for comma-separated accountline IDs; optional amount in cents and register_id |
| POST | `/checkout/pos` | Create POS checkout; amount in cents and register_id required |
| GET | `/checkout/status/{checkout_id}` | Retrieve checkout state |
| POST | `/checkout/dismiss/{checkout_id}` | Request dismissal |
| POST | `/checkout/finalize/{checkout_id}/{accountlines}` | Verify completed patron checkout and post/apply payment; optional register_id |
| POST | `/webhook` | Receive signed Square notification |

The staff endpoints require authorized Koha access. The webhook uses Square signature validation. The cash worker calls Square's `POST /v2/payments` directly through the shared API helper; it does not use the Terminal checkout endpoints.

### Configuration storage

The plugin stores configuration through Koha's plugin data mechanism. Key settings include `SquareAccessToken`, `SquareEnvironment`, `Currency`, `SquareVersion`, `EnableCashSync`, `PauseCashSync`, `EmergencyCashStop`, `CashLocationMapping`, `CashRegisterBoundaries`, and `CashConfigFingerprint`. The card register-to-device mapping is stored under `RegisterMapping`.

Cash mappings and boundaries are saved as YAML mappings keyed by numeric register ID. General configuration and card assignments should be managed through the UI. The SHA-256 fingerprint is derived from the token, environment, currency, and API version and is used to detect changes; it is not encryption or a replacement for protecting stored credentials.

### Cash synchronization ledger

Table: `koha_plugin_com_bywatersolutions_squareterminal_cash_payments` (qualified plugin table name).

| Column | Purpose |
| --- | --- |
| `id` | Internal ledger primary key |
| `accountlines_id` | Unique original Koha payment |
| `register_id` | Original Koha register |
| `location_id` | Saved Square destination |
| `environment`, `currency` | Saved payment context |
| `config_fingerprint` | Credential/configuration identity at queue time |
| `amount_cents` | Positive amount in minor units |
| `idempotency_key` | Unique persisted Square request key |
| `request_payload` | Original serialized request, preserved for audit and validation |
| `square_payment_id` | Square identifier, including returned IDs on unverified outcomes |
| `status` | Pending, submitting, synced, needs_review or cancelled |
| `attempts` | Number of recorded submission attempts |
| `last_error` | Stored reason for non-successful processing |
| `next_attempt_at` | Reserved retry-related field; does not enable automatic retry |
| `created_on`, `updated_on`, `synced_on` | Ledger timestamps |

Unique indexes on accountline ID and idempotency key protect against duplicate queue entries. A database-specific advisory lock coordinates queueing, processing and configuration changes. The attempt is persisted before the network call, with no transaction held open merely to wait for Square's response. The ledger is retained for reconciliation; an interrupted request is not assumed to have failed.

### Security and operational safeguards

- Keep secrets out of source control, shell history, logs and sample screenshots.
- Limit access to configuration, instance shells, backups and audit information.
- Use HTTPS with normal certificate validation.
- Keep Square credentials and environment consistent.
- Keep the ledger and the original Koha records intact.
- Do not override validation restrictions or perform unreviewed replay/refund operations.
- Use small batches during acceptance testing.
- Check emergency/regular pause state and outstanding work independently.
- Monitor real financial records and resolve discrepancies promptly; technical controls reduce risk but do not eliminate the need for reconciliation.

## 16. Development and releases

### Development setup

Install Node.js development dependencies in the repository:

```bash
npm install
npx gulp build
```

The second command builds a KPZ locally. Inspect the archive and confirm that the Perl modules, template, JS, API definition, and any intended deployed worker files are present.

A development setup using Koha Testing Docker (adjust the source checkout path to your machine):

```bash
ktd --name square-terminal --proxy --single-plugin ~/git/koha-plugins/square-terminal up -d
ktd --name square-terminal --wait-ready 120
ktd --name square-terminal --shell --run "cd /kohadevbox/koha && perl misc/devel/install_plugins.pl"
ktd --name square-terminal --shell
```

In the KTD shell, change to the mounted plugin checkout. If running the repository at `~/koha-plugin-square-terminal`:

```bash
cd ~/koha-plugin-square-terminal
PLUGIN=Koha/Plugin/Com/ByWaterSolutions/SquareTerminal

perl -I. -I/kohadevbox/koha -c "$PLUGIN.pm"
perl -I. -I/kohadevbox/koha -c "$PLUGIN/API.pm"
perl -I. -I/kohadevbox/koha -c "$PLUGIN/CashPayments.pm"
perl -I. -I/kohadevbox/koha -c scripts/cash-sync.pl
prove -v -r -I. -I/kohadevbox/koha t/
git diff --check
```

After changes to plugin methods or schema, reinitialize plugins in KTD from the Koha checkout with `perl misc/devel/install_plugins.pl`. If necessary, use the KTD `restart_all` helper to reload cached code. These are development commands, not a generic Production restart procedure.

### Cash test suite

**Warning:** Several current integration tests depend on a specific disposable `koha_kohadev` fixture database, known accountlines (including 1144 and 1146), an empty ledger, and disabled saved cash synchronization. They use mocked Square requests, transactional rollbacks or targeted fixture cleanup. Do not run the full suite against a library database or against the Sandbox instance after it has accumulated real acceptance-test ledger entries.

On a prepared isolated test fixture:

```bash
prove -v -I. -I/kohadevbox/koha scripts/test-cash-*.pl
```

| Test script | Coverage |
| --- | --- |
| `test-cash-config.pl` | Location validation, USD requirement, fingerprints and activation boundaries |
| `test-cash-config-protection.pl` | Prevent abandoning queued and unqueued work |
| `test-cash-config-transaction.pl` | Atomic configuration storage and rollback |
| `test-cash-locking.pl` | Shared lock acquisition, contention and release |
| `test-cash-queue.pl` | Candidate selection, payload and idempotency persistence |
| `test-cash-submission.pl` | Mocked Square requests and response validation |
| `test-cash-validation.pl` | Original payment, register, configuration and duplicate guards |
| `test-cash-worker-config.pl` | Worker configuration verification |
| `test-cash-worker-queue.pl` | Queue batches, persistence and concurrent worker protection |
| `test-cash-worker-submission.pl` | Sandbox submission transitions, pause and emergency stop |
| `test-cash-worker-production.pl` | Production authorization, revocation, submission controls and mocked financial responses |
| `test-cash-cli-production.pl` | Packaged production CLI, authorization options, exit codes and duplicate prevention |
| `t/12-cash-production-config.t` | Configuration save behavior and production authorization persistence |
| `test-cash-worker-failures.pl` | Voids, uncertain failures and duplicate prevention |
| `test-cash-cli.pl` | CLI arguments and disabled configuration |
| `test-cash-cli-enabled.pl` | Enabled CLI scenarios with mocked Square responses |
| `test-cash-reconciliation.pl` | Totals, filters, discrepancies and safe history contents |

The original development checkpoint passed 415 assertions across 14 standalone scripts. The production-readiness checkpoint passed 425 assertions across 13 CI test files, including isolated queue fixtures, production authorization, mocked API submissions, the packaged CLI, and configuration saving.

Run the CI suite in a disposable KTD environment:

    prove -r -I. -I/kohadevbox/koha t/

The newer isolated integration tests preserve existing synchronization records. Some legacy standalone development scripts still require specific fixture data and an empty ledger. Do not delete genuine synchronization records to satisfy those test assumptions.

### Release procedure

Use the repository's versioning lifecycle, not manually created GitHub UI tags or releases.

Before tagging:

1. Review changes, update CHANGELOG.md, and verify the README describes the specific release accurately.
2. Ensure the minimum supported Koha version and plugin release version agree across Perl metadata, PLUGIN.yml, package.json and documentation where applicable.
3. Confirm the release package contains all required runtime files; if the script is not packaged, explicitly document its supported deployment path.
4. Confirm CI coverage, isolated integration test results and Sandbox acceptance results. The existing `t/` suite is not automatically equivalent to all standalone cash development tests.
5. Review the production authorization safeguards and rollout decision. Passing automated and Sandbox tests does not replace a controlled live merchant-account pilot.

Run the appropriate version bump after the changes are committed and reviewed:

```bash
npm version patch    # or minor, or major, as appropriate
git push --follow-tags
```

The existing release lifecycle updates version metadata, stamps the Unreleased changelog section, creates the version tag, and opens the next changelog cycle. Pushing the tag triggers the configured CI workflow for testing, KPZ packaging and release publication. Confirm the actual workflow and outputs before distributing the release.

## 17. References

- [Plugin source and issue tracker](https://github.com/bywatersolutions/koha-plugin-square-terminal)
- [Plugin releases](https://github.com/bywatersolutions/koha-plugin-square-terminal/releases)
- [Koha manual: point of sale](https://koha-community.org/manual/latest/en/html/cash_management.html)
- [Koha manual: cash management](https://koha-community.org/manual/latest/en/html/tools.html#cash-management)
- [Square Developer Console](https://developer.squareup.com/apps)
- [Square Terminal API](https://developer.squareup.com/docs/terminal-api/overview)
- [Square Devices API](https://developer.squareup.com/reference/square/devices)
- [Create device code](https://developer.squareup.com/reference/square/devices-api/create-device-code)
- [Get device code](https://developer.squareup.com/reference/square/devices-api/get-device-code)
- [List Square devices](https://developer.squareup.com/reference/square/devices-api/list-devices)
- [Square locations](https://developer.squareup.com/reference/square/locations-api/list-locations)
- [Record cash payments](https://developer.squareup.com/docs/payments-api/take-payments/cash-payments)
- [Get payment](https://developer.squareup.com/reference/square/payments-api/get-payment)
- [Webhook notification setup](https://developer.squareup.com/docs/webhooks/step1createurl)
- [Webhook validation](https://developer.squareup.com/docs/webhooks/step3validate)

## 18. Author and license

Laura Escamilla  
ByWater Solutions

Licensed under the [GNU General Public License v3.0](https://www.gnu.org/licenses/gpl-3.0). See [LICENSE](LICENSE) for the complete license text.
