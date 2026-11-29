# Linked Gate AMAZON

A ListenBrainz-compatible scrobbler for the Apple Music app for Windows, designed for use with Younithm.

## Setup

1. **Prerequisite:** [Ampify](https://github.com/Shirowwww/ampify) must be installed.
2. Clone the repo. Open a terminal session, and from inside the AMAZON folder, run:

   ```powershell
   .\setup.ps1
   ```

3. Enter the server URL for your ListenBrainz-compatible endpoint when prompted. (Due to Ampify restrictions, HTTPS is required.)
4. After installation, in Apple Music, open **Linked Gate Settings** in the sidebar and choose **Set up**. Enter your user token, use **Test connection** to verify everything's OK, then **Save connection**.

To switch your server, re-run the setup script.

If using Linked Gate AMAZON in conjunction with Younithm, leave *Send Younithm-specific metadata* enabled. This sends some additional Apple Music catalog data to your Younithm server to enhance matching.
