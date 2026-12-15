// Generate a Microsoft Graph POST /applications body. No network or credential access.
import {pathToFileURL} from 'node:url';

export function registration(origin) {
  const url = new URL(origin);
  if (url.protocol !== 'https:' || url.origin !== origin || url.username || url.password)
    throw new Error('Expected exact public HTTPS account origin');
  return {
    displayName: 'Imba Context',
    signInAudience: 'AzureADandPersonalMicrosoftAccount',
    api: {requestedAccessTokenVersion: 2},
    web: {
      redirectUris: [origin+'/calendar-sync/oauth/outlook/callback'],
      implicitGrantSettings: {enableAccessTokenIssuance:false,enableIdTokenIssuance:false}
    },
    requiredResourceAccess:[{
      resourceAppId:'00000003-0000-0000-c000-000000000000',
      resourceAccess:[
        {type:'Scope',id:'e1fe6dd8-ba31-4d61-89e7-88639da4683d'}, // User.Read
        {type:'Scope',id:'1ec239c2-d7c9-4623-a91a-a9775856bb36'}, // Calendars.ReadWrite
      ]
    }]
  };
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
  console.log(JSON.stringify(registration(process.argv[2]),null,2));
}
