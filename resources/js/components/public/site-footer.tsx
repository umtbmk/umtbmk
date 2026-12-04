import { Link, usePage } from '@inertiajs/react';
import { Building2, Mail, MapPin, Phone } from 'lucide-react';
import { BrandLockup } from '@/components/public/brand-lockup';
import { navHref } from '@/components/public/nav-items';
import { NewsletterForm } from '@/components/public/newsletter-form';
import { SocialLinks } from '@/components/public/social-links';
import { useT } from '@/hooks/use-t';
import type { TranslationKey } from '@/i18n';

const organisationLinks: { label: TranslationKey; path: string }[] = [
    { label: 'footer.about', path: 'about' },
    { label: 'footer.history', path: 'about/history' },
    { label: 'footer.leadership', path: 'about/leadership' },
    { label: 'footer.structure', path: 'about/structure' },
    { label: 'footer.contact', path: 'contact' },
];

const footerLinkClass =
    'text-sm text-white/80 underline-offset-4 hover:text-white hover:underline';

export function SiteFooter() {
    const { t, locale } = useT();
    const { site, navigation } = usePage().props;
    const sections = navigation.filter((item) => item.key !== 'home');

    return (
        <footer className="mt-16 bg-navy text-white">
            <div className="wide-container grid gap-10 py-12 md:grid-cols-2 lg:grid-cols-12">
                <div className="space-y-4 lg:col-span-4">
                    <BrandLockup tone="light" />
                    <p className="max-w-sm text-sm leading-relaxed text-white/75">
                        {t('site.tagline')}
                    </p>
                    <SocialLinks className="-ms-2" />
                    <div className="max-w-sm pt-2">
                        <NewsletterForm />
                    </div>
                </div>

                <nav
                    aria-labelledby="footer-sections"
                    className="lg:col-span-3"
                >
                    <h2
                        id="footer-sections"
                        className="mb-4 text-sm font-bold text-white"
                    >
                        {t('footer.sections')}
                    </h2>
                    <ul className="grid grid-cols-2 gap-x-6 gap-y-2.5">
                        {sections.map((item) => (
                            <li key={item.key}>
                                <Link
                                    href={item.url}
                                    className={footerLinkClass}
                                >
                                    {item.name}
                                </Link>
                            </li>
                        ))}
                    </ul>
                </nav>

                <nav
                    aria-labelledby="footer-organisation"
                    className="lg:col-span-2"
                >
                    <h2
                        id="footer-organisation"
                        className="mb-4 text-sm font-bold text-white"
                    >
                        {t('footer.organisation')}
                    </h2>
                    <ul className="space-y-2.5">
                        {organisationLinks.map((item) => (
                            <li key={item.path}>
                                <Link
                                    href={navHref(locale, item.path)}
                                    className={footerLinkClass}
                                >
                                    {t(item.label)}
                                </Link>
                            </li>
                        ))}
                    </ul>
                </nav>

                <div className="lg:col-span-3">
                    <h2 className="mb-4 text-sm font-bold text-white">
                        {t('footer.contactInfo')}
                    </h2>
                    <address className="not-italic">
                        <dl className="space-y-3 text-sm">
                            {(
                                [
                                    {
                                        icon: Building2,
                                        label: t('footer.city'),
                                        value: site.city,
                                    },
                                    {
                                        icon: MapPin,
                                        label: t('footer.country'),
                                        value: site.country,
                                    },
                                ] as const
                            ).map(
                                ({ icon: Icon, label, value }) =>
                                    value && (
                                        <div
                                            key={label}
                                            className="flex gap-2.5"
                                        >
                                            <Icon
                                                className="mt-0.5 size-4 shrink-0 text-[#9cc7f2]"
                                                aria-hidden="true"
                                            />
                                            <dt className="text-white/60">
                                                {label}:
                                            </dt>
                                            <dd className="font-semibold text-white">
                                                {value}
                                            </dd>
                                        </div>
                                    ),
                            )}
                            {site.phone && (
                                <div className="flex gap-2.5">
                                    <Phone
                                        className="mt-0.5 size-4 shrink-0 text-[#9cc7f2]"
                                        aria-hidden="true"
                                    />
                                    <dt className="text-white/60">
                                        {t('footer.phone')}:
                                    </dt>
                                    <dd>
                                        <a
                                            href={`tel:${site.phone.replace(/\s+/g, '')}`}
                                            dir="ltr"
                                            className="font-semibold text-white hover:underline"
                                        >
                                            {site.phone}
                                        </a>
                                    </dd>
                                </div>
                            )}
                            {site.email && (
                                <div className="flex gap-2.5">
                                    <Mail
                                        className="mt-0.5 size-4 shrink-0 text-[#9cc7f2]"
                                        aria-hidden="true"
                                    />
                                    <dt className="sr-only">
                                        {t('footer.email')}
                                    </dt>
                                    <dd>
                                        <a
                                            href={`mailto:${site.email}`}
                                            className="break-all text-white/85 hover:text-white hover:underline"
                                        >
                                            {site.email}
                                        </a>
                                    </dd>
                                </div>
                            )}
                        </dl>
                    </address>
                </div>
            </div>

            <div className="border-t border-white/15">
                <div className="wide-container flex flex-col gap-3 py-5 text-xs text-white/70 sm:flex-row sm:items-center sm:justify-between">
                    <div className="space-y-1">
                        <p>
                            {t('footer.rights', {
                                year: new Date().getFullYear(),
                            })}
                        </p>
                        <p>
                            {t('footer.developedBy')}{' '}
                            <a
                                href="https://www.linkedin.com/in/badreddine-ouakili-08a82b290/"
                                target="_blank"
                                rel="noopener noreferrer"
                                className="hover:text-white hover:underline"
                            >
                                <bdi dir="ltr">Badreddine Ouakili</bdi>
                            </a>
                        </p>
                    </div>
                    <ul className="flex gap-5">
                        <li>
                            <Link
                                href={navHref(locale, 'legal')}
                                className="hover:text-white hover:underline"
                            >
                                {t('footer.legal')}
                            </Link>
                        </li>
                        <li>
                            <Link
                                href={navHref(locale, 'privacy')}
                                className="hover:text-white hover:underline"
                            >
                                {t('footer.privacy')}
                            </Link>
                        </li>
                    </ul>
                </div>
            </div>
        </footer>
    );
}
