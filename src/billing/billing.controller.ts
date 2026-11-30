import {
  Body,
  Controller,
  Headers,
  HttpCode,
  Post,
  Query,
  Res,
  UseGuards,
} from '@nestjs/common';
import type { Response } from 'express';
import type { RequestAuth } from '../auth/request/jwt-verifier.service';
import { ReqAuth, RequestAuthGuard } from '../auth/request/request-auth.guard';
import type { Envelope } from '../accounts/accounts.repository';
import { BillingService } from './billing.service';

/**
 * Uygulamanın doğrulama uçları (docs/api/billing.md): oturum gerekir,
 * yanıt her zaman HTTP 200 + `{success, code, message, data}` zarfı
 * (`/rpc` gibi). Token hataları 401 `PGRST30x`.
 */
@Controller('billing')
@UseGuards(RequestAuthGuard)
export class BillingController {
  constructor(private readonly billing: BillingService) {}

  @Post('apple/verify')
  @HttpCode(200)
  apple(
    @ReqAuth() auth: RequestAuth,
    @Body() body: unknown,
  ): Promise<Envelope> {
    return this.billing.verifyApple(auth, body);
  }

  @Post('google/verify')
  @HttpCode(200)
  google(
    @ReqAuth() auth: RequestAuth,
    @Body() body: unknown,
  ): Promise<Envelope> {
    return this.billing.verifyGoogle(auth, body);
  }
}

/** Mağazaların sunucudan sunucuya bildirimleri (oturumsuz; imza/OIDC). */
@Controller('billing')
export class BillingWebhookController {
  constructor(private readonly billing: BillingService) {}

  @Post('apple/notifications')
  async appleNotifications(
    @Body() body: unknown,
    @Res() res: Response,
  ): Promise<void> {
    const reply = await this.billing.appleNotification(body);
    res.status(reply.status).json(reply.body);
  }

  @Post('google/rtdn')
  async googleRtdn(
    @Body() body: unknown,
    @Headers('authorization') authorization: string | undefined,
    @Query('token') token: string | undefined,
    @Res() res: Response,
  ): Promise<void> {
    const reply = await this.billing.googleRtdn(body, authorization, token);
    if (reply.body === null) res.status(reply.status).end();
    else res.status(reply.status).json(reply.body);
  }
}
