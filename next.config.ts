import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  images: {
    remotePatterns: [
      // DiceBear generated avatars (used as the default avatar service)
      { protocol: "https", hostname: "api.dicebear.com" },
      // Supabase Storage public URLs (note PDFs, uploaded avatars)
      { protocol: "https", hostname: "**.supabase.co" },
    ],
  },
};

export default nextConfig;
