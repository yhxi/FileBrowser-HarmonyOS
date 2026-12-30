import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';

export interface SavedLogin {
  origin: string;
  username: string;
  password: string;
  session: string;
  otpRequired: boolean;
}

function alias(): asset.AssetMap {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto('filespace-login'));
  return query;
}

export async function readLogin(origin: string): Promise<SavedLogin | undefined> {
  const query = alias();
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
  try {
    const rows = await asset.query(query);
    const bytes = rows[0]?.get(asset.Tag.SECRET) as Uint8Array | undefined;
    if (bytes) {
      const saved = JSON.parse(util.TextDecoder.create('utf-8').decodeToString(bytes)) as SavedLogin;
      if (saved.origin === origin && saved.username) {
        return saved;
      }
    }
    return undefined;
  } catch (error) {
    if ((error as BusinessError).code === asset.ErrorCode.NOT_FOUND) {
      return undefined;
    }
    throw error as Error;
  }
}

export async function writeLogin(login: SavedLogin): Promise<void> {
  const encoder = new util.TextEncoder();
  let secret = encoder.encodeInto(JSON.stringify(login));
  if (secret.byteLength > 1024) {
    const credentials: SavedLogin = {
      origin: login.origin, username: login.username, password: login.password, session: '',
      otpRequired: login.otpRequired
    };
    secret = encoder.encodeInto(JSON.stringify(credentials));
  }
  const attributes = alias();
  attributes.set(asset.Tag.SECRET, secret);
  attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
  attributes.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
  await asset.add(attributes);
}

export async function clearLogin(): Promise<void> {
  try {
    await asset.remove(alias());
  } catch (error) {
    if ((error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) {
      throw error as Error;
    }
  }
}
