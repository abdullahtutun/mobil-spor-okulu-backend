import { Module } from '@nestjs/common';
import { APPLE_ROOT_CA_G3_PEM } from './apple-jws';
import {
  BillingController,
  BillingWebhookController,
} from './billing.controller';
import { BillingRepository } from './billing.repository';
import { APPLE_ROOTS, BillingService } from './billing.service';
import {
  AppleServerApi,
  BILLING_FETCH,
  GoogleOidcVerifier,
  GooglePlayApi,
} from './store-clients';

/**
 * Mağaza içi abonelik (0012_subscriptions.sql, docs/api/billing.md).
 * Testler `BILLING_FETCH` (mağaza HTTP'si) ve `APPLE_ROOTS` (kendi kök
 * sertifikaları) ile değiştirir; gerçek mağazaya hiç gidilmez.
 */
@Module({
  controllers: [BillingController, BillingWebhookController],
  providers: [
    BillingRepository,
    BillingService,
    AppleServerApi,
    GooglePlayApi,
    GoogleOidcVerifier,
    {
      provide: BILLING_FETCH,
      useValue: (...args: Parameters<typeof fetch>) => fetch(...args),
    },
    { provide: APPLE_ROOTS, useValue: [APPLE_ROOT_CA_G3_PEM] },
  ],
})
export class BillingModule {}
