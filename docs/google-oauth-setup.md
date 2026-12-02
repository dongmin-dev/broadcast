# Google OAuth setup

Broadcast reads your calendars through the Google Calendar API with an OAuth client
that you create in your own Google Cloud project. It takes about ten minutes and costs
nothing.

## What the app asks for

Sign-in uses a **Desktop app** client, your default browser, a loopback redirect to
`http://127.0.0.1:<random port>/oauth2redirect` that the app listens on only while you
sign in, and PKCE (S256). You do not register a redirect URI or URL scheme anywhere.

| Scope | Used for |
| --- | --- |
| `https://www.googleapis.com/auth/calendar.events.readonly` | Reading events |
| `https://www.googleapis.com/auth/calendar.calendarlist.readonly` | Listing your calendars; your primary calendar's ID is your email |
| `openid` | Your account's stable Google ID, to tell whether a new sign-in is the same account. No name or email. |

## 1. Project and API

1. Open <https://console.cloud.google.com/>, create a project (for example `Broadcast`)
   and switch to it.
2. **APIs & Services → Library** → **Google Calendar API** → **Enable**.

## 2. Consent screen

Open **APIs & Services → OAuth consent screen** (Google Auth Platform) and click
**Get started** if asked.

1. **App information:** name `Broadcast`, your email as support email.
2. **Audience:** **External**. Contact information: your email. Create.
3. **Audience → Test users → Add users:** add the Google account whose calendar you
   want. Leave the publishing status on **Testing**.
4. **Data Access → Add or remove scopes:** tick the two Calendar scopes above and
   `openid`, then **Update** and **Save**. The Calendar scopes appear under
   *sensitive scopes*; that is expected.

**If the Calendar scopes are not listed:** the panel only shows scopes of APIs enabled
in the current project. Check that the project picker shows the project where you
enabled the Calendar API, then reload the page. If they are still missing, paste the
three scopes into **Manually add scopes** at the bottom of the panel, one per line, and
click **Add to table**:

```text
https://www.googleapis.com/auth/calendar.events.readonly
https://www.googleapis.com/auth/calendar.calendarlist.readonly
openid
```

## 3. OAuth client

1. **Clients → Create client**, application type **Desktop app** (not *Web
   application*, not *iOS*). Name it `Broadcast macOS` and create it.
2. Copy the **Client ID** and **Client secret**, or click **Download JSON**. Google
   shows the full secret only now; if you lose it, add a new secret to the client.

The downloaded JSON lists `"redirect_uris": ["http://localhost"]`. That is expected
and needs no change: Desktop clients accept any loopback address and port.

Google treats a Desktop client secret as not confidential (that is why PKCE is used),
but keep it out of git anyway.

## 4. Give the values to the build

**Xcode:** copy the template and fill in both lines. The file is git-ignored.

```sh
cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig
```

```xcconfig
GOOGLE_CLIENT_ID = 1234567890-abc.apps.googleusercontent.com
GOOGLE_CLIENT_SECRET = GOCSPX-...
```

No quotes. The build passes them to the app as the Info.plist keys `GoogleClientID` and
`GoogleClientSecret`.

**GitHub Actions:** add the same two values as the repository secrets
`GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in your fork, then run **Build App**.

Without a client ID the app still builds and runs. Onboarding then shows
**Google Sign-In Isn’t Set Up**, Settings shows **Not Set Up** with **Open Setup Guide**,
and the menu shows **Set Up Google Calendar…**. The test alarm still works.

## 5. Sign in

At first launch the onboarding window opens. Click **Sign In with Google**; your browser
opens Google's consent page.

1. Choose the account you added as a test user.
2. Google warns **“Google hasn't verified this app”**. That is expected in testing
   mode: click **Continue**.
3. Leave both calendar permissions ticked and continue. If one is unticked, Broadcast
   says it needs both permissions and asks you to sign in again.
4. The browser says “Google has sent the response to the app.” Close the tab, return
   to Broadcast and choose your calendars.

Later, sign out or switch accounts in **Settings** (⌘,). Tokens are stored in your login
Keychain under the service `GoogleCalendarKit`. **Sign Out** revokes access at Google
and deletes them; you can also remove access at <https://myaccount.google.com/permissions>.

**Testing mode signs you out after 7 days.** While the consent screen is in *Testing*,
Google expires refresh tokens after seven days. Broadcast then shows you as signed out
(the menu shows **Sign In to Google Calendar…**); sign in again. Avoiding this would
mean publishing the app, which for these scopes requires Google's verification.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `Error 403: access_denied` | Your account is not a test user. Add it under **Audience → Test users**. |
| `Error 401: invalid_client` | Client ID or secret is wrong, or the client is not a **Desktop app**. |
| `Error 400: redirect_uri_mismatch` | The client is a *Web application* client. Create a **Desktop app** client. |
| Calendar API answers `accessNotConfigured` | Enable the Google Calendar API in this project. |
| The browser never reaches the “response sent” page | Something blocked `127.0.0.1`, such as a firewall. Sign-in waits 5 minutes, then gives up. |
